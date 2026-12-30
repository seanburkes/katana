## Ring-3 support: address-space-backed user tasks, the shared int 0x80 /
## SYSCALL syscall dispatcher, and user fault containment.
##
## Raw probe layout (one 4 KiB page each inside PML4 index 1):
##   0x0000008000000000  code  (user, readable, executable, not writable)
##   0x0000008000001000  data  (user, readable, writable, NX)
##   0x0000008000002000  stack (user, readable, writable, NX; top at +0x1000)
##
## ELF processes use their own linked segments plus the fixed stack window in
## src/elf.nim. All user-memory access goes through src/uaccess.nim.
##
## Tasks own per-task x87/SSE state in src/tasks.nim; the new image after a
## successful SYS_EXEC starts from the default FXSAVE template.

import ./address
import ./memory
import ./paging
import ./exceptions
import ./uaccess
import ./elf
import ./fs
import ./tty
import ./line
import ./signals
import ./tasks
import ./scheduler
import ./fastsyscall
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
  SysOpen* = 6'u64
  SysRead* = 7'u64
  SysClose* = 8'u64
  SysStat* = 9'u64
  SysGetdents* = 10'u64
  SysChdir* = 11'u64
  SysGetcwd* = 12'u64
  SysFwrite* = 13'u64
  SysSeek* = 14'u64
  SysMkdir* = 15'u64
  SysUnlink* = 16'u64
  SysExec* = 17'u64
  SysFork* = 18'u64
  SysDup* = 19'u64
  SysDup2* = 20'u64
  SysPipe* = 21'u64
  SysFcntl* = 22'u64
  SysTcgetattr* = 23'u64
  SysTcsetattr* = 24'u64
  SysSignal* = 25'u64
  SysKill* = 26'u64
  SysGetpid* = 27'u64
  SysSetpgid* = 28'u64
  SysGetpgid* = 29'u64
  SysSetsid* = 30'u64
  SysGetsid* = 31'u64
  SysTcgetpgrp* = 32'u64
  SysTcsetpgrp* = 33'u64
  SysRename* = 34'u64
  SysRmdir* = 35'u64
  SysSymlink* = 36'u64
  SysReadlink* = 37'u64
  SysLstat* = 38'u64
  SysLink* = 39'u64
  SysChmod* = 40'u64
  SysChown* = 41'u64
  SysUtime* = 42'u64
  SysGetuid* = 43'u64
  SysGetgid* = 44'u64
  SysSetuid* = 45'u64
  SysSetgid* = 46'u64
  SysGetenv* = 47'u64
  SysSetenv* = 48'u64
  SysUnsetenv* = 49'u64
  SysEnvEntry* = 50'u64

  SysErr* = 0xFFFFFFFFFFFFFFFF'u64
  SysErrNoMem* = 0xFFFFFFFFFFFFFFF4'u64 # -12
  SysErrFault* = 0xFFFFFFFFFFFFFFF2'u64 # -14
  SysErrChild* = 0xFFFFFFFFFFFFFFF6'u64 # -10
  SysErrInval* = 0xFFFFFFFFFFFFFFEA'u64 # -22
  SysErrNoEnt* = 0xFFFFFFFFFFFFFFFE'u64 # -2
  SysErrNoFd* = 0xFFFFFFFFFFFFFFF7'u64 # -9
  SysErrIsDir* = 0xFFFFFFFFFFFFFFEB'u64 # -21
  SysErrNotDir* = 0xFFFFFFFFFFFFFFEC'u64 # -20
  SysErrTooManyFiles* = 0xFFFFFFFFFFFFFFE8'u64 # -24
  SysErrNameTooLong* = 0xFFFFFFFFFFFFFFDC'u64 # -36
  SysErrExist* = 0xFFFFFFFFFFFFFFEF'u64 # -17
  SysErrFileTooBig* = 0xFFFFFFFFFFFFFFE5'u64 # -27
  SysErrNoSpace* = 0xFFFFFFFFFFFFFFE4'u64 # -28
  SysErrReadOnly* = 0xFFFFFFFFFFFFFFE2'u64 # -30
  SysErrPerm* = 0xFFFFFFFFFFFFFFF3'u64 # -13
  SysErrIo* = 0xFFFFFFFFFFFFFFFB'u64 # -5
  SysErrAgain* = 0xFFFFFFFFFFFFFFF5'u64 # -11
  SysErrPipe* = 0xFFFFFFFFFFFFFFE0'u64 # -32
  SysErrNotEmpty* = 0xFFFFFFFFFFFFFFD9'u64 # -39
  SysErrBusy* = 0xFFFFFFFFFFFFFFF0'u64 # -16
  SysErrLoop* = 0xFFFFFFFFFFFFFFD8'u64 # -40
  SysErrSrch* = 0xFFFFFFFFFFFFFFFD'u64 # -3
  SysErrNotTty* = 0xFFFFFFFFFFFFFFE7'u64 # -25
  SysErrRange* = 0xFFFFFFFFFFFFFFDE'u64 # -34

  FaultExitTag* = 0x8000000000000000'u64
  MaxUserWriteBytes* = 4096'u64
  MaxUserReadBytes* = 4096'u64
  MaxUserPathLen* = 128

static:
  doAssert MaxElfEnvp == TaskEnvMaxVars
  doAssert MaxElfEnvLen == TaskEnvEntryMax

type
  UserImage* = object
    start*: ptr uint8
    length*: uint64

  UserAudit* = object
    syscalls*: uint64
    fastSyscalls*: uint64
    writes*: uint64
    yields*: uint64
    exits*: uint64
    unknownSyscalls*: uint64
    badWrites*: uint64
    badUserCopies*: uint64
    spawns*: uint64
    spawnFaults*: uint64
    execs*: uint64
    execFaults*: uint64
    forks*: uint64
    forkFaults*: uint64
    dups*: uint64
    dup2s*: uint64
    dupFaults*: uint64
    pipes*: uint64
    pipeFaults*: uint64
    pipeReads*: uint64
    pipeWrites*: uint64
    fcntls*: uint64
    fcntlFaults*: uint64
    cowBreaks*: uint64
    cowFaults*: uint64
    waitBlocks*: uint64
    waits*: uint64
    waitErrors*: uint64
    reaps*: uint64
    opens*: uint64
    reads*: uint64
    closes*: uint64
    stats*: uint64
    dirReads*: uint64
    dirEntries*: uint64
    fsErrors*: uint64
    consoleReads*: uint64
    termiosCalls*: uint64
    termiosFaults*: uint64
    signalCalls*: uint64
    killCalls*: uint64
    signalFaults*: uint64
    signalsDelivered*: uint64
    signalsIgnored*: uint64
    getpidCalls*: uint64
    setpgidCalls*: uint64
    setpgidFaults*: uint64
    getpgidCalls*: uint64
    getsidCalls*: uint64
    setsidCalls*: uint64
    setsidFaults*: uint64
    tcgetpgrpCalls*: uint64
    tcsetpgrpCalls*: uint64
    tcsetpgrpFaults*: uint64
    groupKills*: uint64
    signalsStopped*: uint64
    signalsContinued*: uint64
    ttyLines*: uint64
    ttyBytesIn*: uint64
    ttyBytesOut*: uint64
    ttyErases*: uint64
    ttyLineKills*: uint64
    ttyInterrupts*: uint64
    ttyEofs*: uint64
    ttySuspends*: uint64
    ttyOverflows*: uint64
    ttyEchoDrops*: uint64
    chdirs*: uint64
    getcwds*: uint64
    fileWrites*: uint64
    seeks*: uint64
    mkdirs*: uint64
    unlinks*: uint64
    renames*: uint64
    rmdirs*: uint64
    symlinks*: uint64
    readlinks*: uint64
    lstats*: uint64
    links*: uint64
    chmods*: uint64
    chowns*: uint64
    utimes*: uint64
    getuids*: uint64
    getgids*: uint64
    setuids*: uint64
    setgids*: uint64
    credentialErrors*: uint64
    getenvs*: uint64
    setenvs*: uint64
    unsetenvs*: uint64
    envEntries*: uint64
    envErrors*: uint64
    envFaults*: uint64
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
  katanaUserBadWriteStart {.importc: "katana_user_badwrite_start".}: uint8
  katanaUserBadWriteEnd {.importc: "katana_user_badwrite_end".}: uint8
  katanaUserFpStateStart {.importc: "katana_user_fp_state_start".}: uint8
  katanaUserFpStateEnd {.importc: "katana_user_fp_state_end".}: uint8
  katanaUserFpForkStart {.importc: "katana_user_fp_fork_start".}: uint8
  katanaUserFpForkEnd {.importc: "katana_user_fp_fork_end".}: uint8
  katanaUserFpExecStart {.importc: "katana_user_fp_exec_start".}: uint8
  katanaUserFpExecEnd {.importc: "katana_user_fp_exec_end".}: uint8
  katanaUserAvxStateStart {.importc: "katana_user_avx_state_start".}: uint8
  katanaUserAvxStateEnd {.importc: "katana_user_avx_state_end".}: uint8
  katanaUserAvxForkStart {.importc: "katana_user_avx_fork_start".}: uint8
  katanaUserAvxForkEnd {.importc: "katana_user_avx_fork_end".}: uint8
  katanaUserAvxExecStart {.importc: "katana_user_avx_exec_start".}: uint8
  katanaUserAvxExecEnd {.importc: "katana_user_avx_exec_end".}: uint8
  katanaFastProbeStart {.importc: "katana_fast_probe_start".}: uint8
  katanaFastProbeEnd {.importc: "katana_fast_probe_end".}: uint8
  katanaFastForkStart {.importc: "katana_fast_fork_start".}: uint8
  katanaFastForkEnd {.importc: "katana_fast_fork_end".}: uint8
  katanaFastExecStart {.importc: "katana_fast_exec_start".}: uint8
  katanaFastExecEnd {.importc: "katana_fast_exec_end".}: uint8
  katanaFastSpinStart {.importc: "katana_fast_spin_start".}: uint8
  katanaFastSpinEnd {.importc: "katana_fast_spin_end".}: uint8

  writeBounce: array[MaxUserWriteBytes, uint8]
  readBounce: array[MaxUserReadBytes, uint8]
  dirBounce: array[MaxDirBatch * DirEntrySize, uint8]

  userModeReady = false
  syscallCountValue {.volatile.}: uint64 = 0
  fastSyscallCountValue {.volatile.}: uint64 = 0
  writeCountValue {.volatile.}: uint64 = 0
  yieldCountValue {.volatile.}: uint64 = 0
  exitCountValue {.volatile.}: uint64 = 0
  unknownSyscallCountValue {.volatile.}: uint64 = 0
  badWriteCountValue {.volatile.}: uint64 = 0
  badUserCopyCountValue {.volatile.}: uint64 = 0
  spawnCountValue {.volatile.}: uint64 = 0
  spawnFaultCountValue {.volatile.}: uint64 = 0
  execCountValue {.volatile.}: uint64 = 0
  execFaultCountValue {.volatile.}: uint64 = 0
  forkCountValue {.volatile.}: uint64 = 0
  forkFaultCountValue {.volatile.}: uint64 = 0
  dupCountValue {.volatile.}: uint64 = 0
  dup2CountValue {.volatile.}: uint64 = 0
  dupFaultCountValue {.volatile.}: uint64 = 0
  pipeCountValue {.volatile.}: uint64 = 0
  pipeFaultCountValue {.volatile.}: uint64 = 0
  pipeReadCountValue {.volatile.}: uint64 = 0
  pipeWriteCountValue {.volatile.}: uint64 = 0
  fcntlCountValue {.volatile.}: uint64 = 0
  fcntlFaultCountValue {.volatile.}: uint64 = 0
  waitBlockCountValue {.volatile.}: uint64 = 0
  waitCountValue {.volatile.}: uint64 = 0
  waitErrorCountValue {.volatile.}: uint64 = 0
  reapCountValue {.volatile.}: uint64 = 0
  openCountValue {.volatile.}: uint64 = 0
  readCountValue {.volatile.}: uint64 = 0
  closeCountValue {.volatile.}: uint64 = 0
  statCountValue {.volatile.}: uint64 = 0
  dirReadCountValue {.volatile.}: uint64 = 0
  dirEntryCountValue {.volatile.}: uint64 = 0
  fsErrorCountValue {.volatile.}: uint64 = 0
  consoleReadCountValue {.volatile.}: uint64 = 0
  termiosCallCountValue {.volatile.}: uint64 = 0
  termiosFaultCountValue {.volatile.}: uint64 = 0
  signalCallCountValue {.volatile.}: uint64 = 0
  killCallCountValue {.volatile.}: uint64 = 0
  signalFaultCountValue {.volatile.}: uint64 = 0
  signalsDeliveredCountValue {.volatile.}: uint64 = 0
  signalsIgnoredCountValue {.volatile.}: uint64 = 0
  getpidCallCountValue {.volatile.}: uint64 = 0
  setpgidCallCountValue {.volatile.}: uint64 = 0
  setpgidFaultCountValue {.volatile.}: uint64 = 0
  getpgidCallCountValue {.volatile.}: uint64 = 0
  getsidCallCountValue {.volatile.}: uint64 = 0
  setsidCallCountValue {.volatile.}: uint64 = 0
  setsidFaultCountValue {.volatile.}: uint64 = 0
  tcgetpgrpCallCountValue {.volatile.}: uint64 = 0
  tcsetpgrpCallCountValue {.volatile.}: uint64 = 0
  tcsetpgrpFaultCountValue {.volatile.}: uint64 = 0
  groupKillCountValue {.volatile.}: uint64 = 0
  chdirCountValue {.volatile.}: uint64 = 0
  getcwdCountValue {.volatile.}: uint64 = 0
  fileWriteCountValue {.volatile.}: uint64 = 0
  seekCountValue {.volatile.}: uint64 = 0
  mkdirCountValue {.volatile.}: uint64 = 0
  unlinkCountValue {.volatile.}: uint64 = 0
  renameCountValue {.volatile.}: uint64 = 0
  rmdirCountValue {.volatile.}: uint64 = 0
  symlinkCountValue {.volatile.}: uint64 = 0
  readlinkCountValue {.volatile.}: uint64 = 0
  lstatCountValue {.volatile.}: uint64 = 0
  linkCountValue {.volatile.}: uint64 = 0
  chmodCountValue {.volatile.}: uint64 = 0
  chownCountValue {.volatile.}: uint64 = 0
  utimeCountValue {.volatile.}: uint64 = 0
  getuidCountValue {.volatile.}: uint64 = 0
  getgidCountValue {.volatile.}: uint64 = 0
  setuidCountValue {.volatile.}: uint64 = 0
  setgidCountValue {.volatile.}: uint64 = 0
  credentialErrorCountValue {.volatile.}: uint64 = 0
  getenvCountValue {.volatile.}: uint64 = 0
  setenvCountValue {.volatile.}: uint64 = 0
  unsetenvCountValue {.volatile.}: uint64 = 0
  envEntryCountValue {.volatile.}: uint64 = 0
  envErrorCountValue {.volatile.}: uint64 = 0
  envFaultCountValue {.volatile.}: uint64 = 0
  userFaultCountValue {.volatile.}: uint64 = 0
  lastFaultVectorValue {.volatile.}: uint64 = 0
  lastFaultRipValue {.volatile.}: uint64 = 0
  lastFaultCr2Value {.volatile.}: uint64 = 0
  faultCountByVector {.volatile.}: array[32, uint64]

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

proc userImageBadWrite*(): UserImage =
  imageFrom(addr katanaUserBadWriteStart, addr katanaUserBadWriteEnd)

proc userImageFpState*(): UserImage =
  imageFrom(addr katanaUserFpStateStart, addr katanaUserFpStateEnd)

proc userImageFpFork*(): UserImage =
  imageFrom(addr katanaUserFpForkStart, addr katanaUserFpForkEnd)

proc userImageFpExec*(): UserImage =
  imageFrom(addr katanaUserFpExecStart, addr katanaUserFpExecEnd)

proc userImageAvxState*(): UserImage =
  imageFrom(addr katanaUserAvxStateStart, addr katanaUserAvxStateEnd)

proc userImageAvxFork*(): UserImage =
  imageFrom(addr katanaUserAvxForkStart, addr katanaUserAvxForkEnd)

proc userImageAvxExec*(): UserImage =
  imageFrom(addr katanaUserAvxExecStart, addr katanaUserAvxExecEnd)

proc userImageFastProbe*(): UserImage =
  imageFrom(addr katanaFastProbeStart, addr katanaFastProbeEnd)

proc userImageFastFork*(): UserImage =
  imageFrom(addr katanaFastForkStart, addr katanaFastForkEnd)

proc userImageFastExec*(): UserImage =
  imageFrom(addr katanaFastExecStart, addr katanaFastExecEnd)

proc userImageFastSpin*(): UserImage =
  imageFrom(addr katanaFastSpinStart, addr katanaFastSpinEnd)

proc userModeInitialized*(): bool {.inline.} =
  userModeReady

proc userAuditSnapshot*(): UserAudit =
  var guard = irqLock()
  result.syscalls = syscallCountValue
  result.fastSyscalls = fastSyscallCountValue
  result.writes = writeCountValue
  result.yields = yieldCountValue
  result.exits = exitCountValue
  result.unknownSyscalls = unknownSyscallCountValue
  result.badWrites = badWriteCountValue
  result.badUserCopies = badUserCopyCountValue
  result.spawns = spawnCountValue
  result.spawnFaults = spawnFaultCountValue
  result.execs = execCountValue
  result.execFaults = execFaultCountValue
  result.forks = forkCountValue
  result.forkFaults = forkFaultCountValue
  result.dups = dupCountValue
  result.dup2s = dup2CountValue
  result.dupFaults = dupFaultCountValue
  result.pipes = pipeCountValue
  result.pipeFaults = pipeFaultCountValue
  result.pipeReads = pipeReadCountValue
  result.pipeWrites = pipeWriteCountValue
  result.fcntls = fcntlCountValue
  result.fcntlFaults = fcntlFaultCountValue
  let cow = cowAuditSnapshot()
  result.cowBreaks = cow.breaks
  result.cowFaults = cow.failures
  result.waitBlocks = waitBlockCountValue
  result.waits = waitCountValue
  result.waitErrors = waitErrorCountValue
  result.reaps = reapCountValue
  result.opens = openCountValue
  result.reads = readCountValue
  result.closes = closeCountValue
  result.stats = statCountValue
  result.dirReads = dirReadCountValue
  result.dirEntries = dirEntryCountValue
  result.fsErrors = fsErrorCountValue
  result.consoleReads = consoleReadCountValue
  result.termiosCalls = termiosCallCountValue
  result.termiosFaults = termiosFaultCountValue
  result.signalCalls = signalCallCountValue
  result.killCalls = killCallCountValue
  result.signalFaults = signalFaultCountValue
  result.signalsDelivered = signalsDeliveredCountValue
  result.signalsIgnored = signalsIgnoredCountValue
  result.getpidCalls = getpidCallCountValue
  result.setpgidCalls = setpgidCallCountValue
  result.setpgidFaults = setpgidFaultCountValue
  result.getpgidCalls = getpgidCallCountValue
  result.getsidCalls = getsidCallCountValue
  result.setsidCalls = setsidCallCountValue
  result.setsidFaults = setsidFaultCountValue
  result.tcgetpgrpCalls = tcgetpgrpCallCountValue
  result.tcsetpgrpCalls = tcsetpgrpCallCountValue
  result.tcsetpgrpFaults = tcsetpgrpFaultCountValue
  result.groupKills = groupKillCountValue
  let taskAudit = taskAuditSnapshot()
  result.signalsStopped = taskAudit.signalsStopped
  result.signalsContinued = taskAudit.signalsContinued
  let ttyAudit = ttyAuditSnapshot()
  result.ttyLines = ttyAudit.lines
  result.ttyBytesIn = ttyAudit.bytesIn
  result.ttyBytesOut = ttyAudit.bytesOut
  result.ttyErases = ttyAudit.erases
  result.ttyLineKills = ttyAudit.lineKills
  result.ttyInterrupts = ttyAudit.interrupts
  result.ttyEofs = ttyAudit.eofs
  result.ttySuspends = ttyAudit.suspends
  result.ttyOverflows = ttyAudit.overflows
  result.ttyEchoDrops = ttyEchoDrops()
  result.chdirs = chdirCountValue
  result.getcwds = getcwdCountValue
  result.fileWrites = fileWriteCountValue
  result.seeks = seekCountValue
  result.mkdirs = mkdirCountValue
  result.unlinks = unlinkCountValue
  result.renames = renameCountValue
  result.rmdirs = rmdirCountValue
  result.symlinks = symlinkCountValue
  result.readlinks = readlinkCountValue
  result.lstats = lstatCountValue
  result.links = linkCountValue
  result.chmods = chmodCountValue
  result.chowns = chownCountValue
  result.utimes = utimeCountValue
  result.getuids = getuidCountValue
  result.getgids = getgidCountValue
  result.setuids = setuidCountValue
  result.setgids = setgidCountValue
  result.credentialErrors = credentialErrorCountValue
  result.getenvs = getenvCountValue
  result.setenvs = setenvCountValue
  result.unsetenvs = unsetenvCountValue
  result.envEntries = envEntryCountValue
  result.envErrors = envErrorCountValue
  result.envFaults = envFaultCountValue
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

proc snapshotTaskEnv(id: TaskId,
    envs: var array[MaxElfEnvp, ElfArg]): int =
  let count = taskEnvCount(id)
  let n = if count > MaxElfEnvp: MaxElfEnvp else: count
  for i in 0 ..< n:
    envs[i] = ElfArg()
    var buf: array[TaskEnvEntryMax, uint8]
    var outLen = 0'u64
    if taskEnvEntry(id, i, addr buf[0], uint64(TaskEnvEntryMax),
        outLen) != teOk or outLen > uint64(MaxElfEnvLen):
      return -1
    envs[i].length = outLen
    for b in 0 ..< int(outLen):
      envs[i].bytes[b] = buf[b]
  n

proc spawnElfKernel*(image: ptr uint8, imageLen: uint64,
    args: ptr UncheckedArray[ElfArg], argc: int,
    outError: var ElfError, parentId: TaskId = 0'u32): TaskId =
  ## Kernel-side spawn path used by self-tests; user spawn goes through
  ## SYS_SPAWN with a user image pointer.
  var envElfs: array[MaxElfEnvp, ElfArg]
  let envCount = snapshotTaskEnv(parentId, envElfs)
  if envCount < 0:
    outError = elfInvalidArgument
    return 0'u32
  var res = loadElf64Kernel(image, imageLen, args, argc,
    cast[ptr UncheckedArray[ElfArg]](addr envElfs[0]), envCount)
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
  of elfReadError:
    SysErrIo
  of elfOutOfMemory:
    SysErrNoMem
  of elfTooManyArguments, elfArgumentTooLong, elfInvalidArgument:
    SysErrInval
  else:
    SysErrInval

proc errnoForFs(err: FsError): uint64 =
  case err
  of fsNotFound: SysErrNoEnt
  of fsNotDir: SysErrNotDir
  of fsIsDir: SysErrIsDir
  of fsBadHandle: SysErrNoFd
  of fsNameTooLong: SysErrNameTooLong
  of fsTooManyFiles: SysErrTooManyFiles
  of fsExists: SysErrExist
  of fsNotEmpty: SysErrNotEmpty
  of fsBusy: SysErrBusy
  of fsNoSpace: SysErrNoSpace
  of fsReadOnly: SysErrReadOnly
  of fsFileTooBig: SysErrFileTooBig
  of fsPermission: SysErrPerm
  of fsIoError, fsNoDataDisk, fsBadWritable: SysErrIo
  of fsWouldBlock: SysErrAgain
  of fsBrokenPipe: SysErrPipe
  of fsLoop: SysErrLoop
  else: SysErrInval

proc copyPathFromUser(pathVa: uint64,
    dst: var array[MaxUserPathLen, uint8],
    outLen: var uint64): UaccessError =
  copyStringFromUser(addr dst[0], uint64(MaxUserPathLen), pathVa, outLen)

proc encodeStatWire(stat: FsStat, wire: var array[StatSize, uint8]) =
  for i in 0 ..< StatSize:
    wire[i] = 0'u8
  let kindWire = fsKindWire(stat.kind)
  let fields = [kindWire, stat.size, uint64(stat.mode), uint64(stat.uid),
    uint64(stat.gid), stat.atime, stat.mtime, stat.ctime]
  for f in 0 ..< fields.len:
    for b in 0 ..< 8:
      wire[f * 8 + b] = uint8((fields[f] shr (b * 8)) and 0xFF'u64)

type
  FsImageCtx = object
    node: int
    length: uint64
    readFailed: bool

proc fsImageReader(ctx: pointer, offset: uint64, dst: ptr uint8,
    length: uint64): bool {.nimcall.} =
  let c = cast[ptr FsImageCtx](ctx)
  if c.length < offset or length > c.length - offset:
    c.readFailed = true
    return false
  if length == 0'u64:
    return true
  if dst.isNil:
    c.readFailed = true
    return false
  var got = 0'u64
  let err = fsNodeReadAt(c.node, offset, dst, length, got)
  if err != fsOk or got != length:
    c.readFailed = true
    return false
  true

proc loadElfNode(node: int, imageLen: uint64,
    args: ptr UncheckedArray[ElfArg], argc: int,
    envs: ptr UncheckedArray[ElfArg], envc: int): ElfLoadResult =
  var ctx = FsImageCtx(node: node, length: imageLen)
  result = loadElf64Reader(fsImageReader, addr ctx, imageLen, args, argc,
    envs, envc)
  if result.error == elfImageFault and ctx.readFailed:
    result.error = elfReadError

proc loadElfPathForTask*(owner: TaskId, path: ptr uint8, pathLen: uint64,
    args: ptr UncheckedArray[ElfArg], argc: int,
    outError: var uint64): ElfLoadResult =
  ## Resolve a path against `owner`'s cwd and load an ELF from any readable VFS
  ## file node. `outError` is 0 on success or a negative syscall errno value;
  ## on failure the returned result has no owned address space. Zero supplied
  ## arguments synthesize `argv[0]` from `path`; explicit args pass verbatim.
  outError = 0'u64
  result = ElfLoadResult(error: elfInvalidArgument)
  var node = -1
  let resolveErr = fsResolveForTask(owner, path, pathLen, node)
  if resolveErr != fsOk:
    outError = errnoForFs(resolveErr)
    return
  var stat: FsStat
  let statErr = fsNodeStat(node, stat)
  if statErr != fsOk:
    outError = errnoForFs(statErr)
    return
  if stat.kind != fkFile:
    outError = SysErrIsDir
    return
  let accessErr = fsNodeAccessForTask(owner, node, FsPermExec)
  if accessErr != fsOk:
    outError = errnoForFs(accessErr)
    return
  var envElfs: array[MaxElfEnvp, ElfArg]
  let envCount = snapshotTaskEnv(owner, envElfs)
  if envCount < 0:
    outError = SysErrIo
    return
  var synthArgs: array[1, ElfArg]
  var loadArgs = args
  var loadArgc = argc
  if argc == 0:
    if path.isNil or pathLen == 0 or pathLen > uint64(MaxElfArgLen):
      outError = SysErrInval
      return
    synthArgs[0] = ElfArg()
    let pp = cast[ptr UncheckedArray[uint8]](path)
    for i in 0 ..< int(pathLen):
      synthArgs[0].bytes[i] = pp[i]
    synthArgs[0].length = pathLen
    loadArgs = cast[ptr UncheckedArray[ElfArg]](addr synthArgs[0])
    loadArgc = 1
  result = loadElfNode(node, stat.size, loadArgs, loadArgc,
    cast[ptr UncheckedArray[ElfArg]](addr envElfs[0]), envCount)
  if result.error != elfOk:
    outError = errnoForElf(result.error)

proc spawnPathForTask*(owner: TaskId, path: ptr uint8, pathLen: uint64,
    args: ptr UncheckedArray[ElfArg], argc: int,
    outError: var uint64): TaskId =
  ## Resolve a path against `owner`'s cwd, load the ELF, and spawn it as a child
  ## of `owner`. `outError` is 0 on success or a negative syscall errno value.
  var res = loadElfPathForTask(owner, path, pathLen, args, argc, outError)
  if outError != 0'u64:
    return 0'u32
  let pid = spawnLoadedElf(res, owner)
  if pid == 0'u32:
    outError = SysErrNoMem
    return 0'u32
  pid

proc spawnInitProcess*(path: string, outError: var uint64): TaskId =
  ## Kernel-side normal-boot path: spawn `/bin/init` from the read-only initramfs
  ## as a child of task 0.
  spawnPathForTask(0'u32, cast[ptr uint8](path.cstring), uint64(path.len),
    nil, 0, outError)

proc copyArgvFromUser(argvVa: uint64, argc: uint64,
    args: var array[MaxElfArgc, ElfArg]): uint64 =
  ## Returns 0 on success or one of the negative syscall errno constants.
  if argc == 0'u64:
    return 0'u64
  if argvVa == 0'u64:
    return SysErrFault
  var ptrs: array[MaxElfArgc, uint64]
  if copyFromUser(addr ptrs[0], argvVa, argc * 8'u64) != uaOk:
    return SysErrFault
  var i = 0'u64
  while i < argc:
    let sva = ptrs[int(i)]
    if sva == 0'u64:
      return SysErrFault
    var outLen = 0'u64
    let err = copyStringFromUser(
      cast[ptr uint8](addr args[int(i)].bytes[0]), MaxElfArgLen, sva,
      outLen)
    if err == uaFault:
      return SysErrFault
    if err != uaOk:
      return SysErrInval
    args[int(i)].length = outLen
    i = i + 1'u64
  0'u64

proc copyEnvNameFromUser(nameVa: uint64,
    dst: var array[TaskEnvNameMax + 1, uint8],
    outLen: var uint64): uint64 =
  let err = copyStringFromUser(addr dst[0], uint64(TaskEnvNameMax + 1),
    nameVa, outLen)
  if err == uaOk:
    if outLen > uint64(TaskEnvNameMax):
      return SysErrInval
    return 0'u64
  if err == uaFault:
    return SysErrFault
  SysErrInval

proc copyEnvValueFromUser(valueVa: uint64,
    dst: var array[TaskEnvValueMax + 1, uint8],
    outLen: var uint64): uint64 =
  let err = copyStringFromUser(addr dst[0], uint64(TaskEnvValueMax + 1),
    valueVa, outLen)
  if err == uaOk:
    if outLen > uint64(TaskEnvValueMax):
      return SysErrInval
    return 0'u64
  if err == uaFault:
    return SysErrFault
  SysErrInval

proc rewriteExecFrame(frame: ptr ExceptionFrame, entry, initialRsp: uint64) =
  ## Rewrite a ring-3 syscall trap frame so iretq enters the new image with
  ## zeroed general-purpose registers and the loader-built initial stack.
  frame.r15 = 0'u64
  frame.r14 = 0'u64
  frame.r13 = 0'u64
  frame.r12 = 0'u64
  frame.r11 = 0'u64
  frame.r10 = 0'u64
  frame.r9 = 0'u64
  frame.r8 = 0'u64
  frame.rbp = 0'u64
  frame.rdi = 0'u64
  frame.rsi = 0'u64
  frame.rdx = 0'u64
  frame.rcx = 0'u64
  frame.rbx = 0'u64
  frame.rax = 0'u64
  frame.rip = entry
  # The CPU-pushed user rsp/ss follow the normalized ExceptionFrame on the
  # kernel stack. Update them so the existing iretq path lands on the new stack.
  let tail = cast[ptr UncheckedArray[uint64]](
    cast[uint64](frame) + uint64(sizeof(ExceptionFrame)))
  tail[0] = initialRsp
  tail[1] = uint64(UserDataSelectorRpl3)

proc broadcastTerminalSignal(sig: uint64) =
  let res = fsSendSignalToForegroundGroup(sig, taskCurrentId())
  signalsDeliveredCountValue = signalsDeliveredCountValue + res.queued
  signalsIgnoredCountValue = signalsIgnoredCountValue + res.ignored
  if res.queued > 0'u64:
    ttyClearReadInterrupt()

proc userSyscallDispatch(frame: ptr ExceptionFrame) {.nimcall.} =
  syscallCountValue = syscallCountValue + 1'u64
  if frame.errorCode == FastSyscallMarker:
    fastSyscallCountValue = fastSyscallCountValue + 1'u64
  if taskApplyPendingSignalInTrap(frame, true):
    return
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
    let owner = taskCurrentId()
    var kind: FsFdKind
    var access: uint8
    if not fsFdInfoForTask(owner, 1, kind, access):
      badWriteCountValue = badWriteCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    if kind == fdkTerminal:
      if not ttyCanWrite(access):
        badWriteCountValue = badWriteCountValue + 1'u64
        frame.rax = SysErrNoFd
        return
      discard ttyWriteBytes(addr writeBounce[0], length)
      writeCountValue = writeCountValue + 1'u64
      frame.rax = length
      return
    if kind == fdkPipe:
      var wrote = 0'u64
      let err = fsPipeWriteForTask(owner, 1, addr writeBounce[0], length,
        wrote)
      if err == fsWouldBlock:
        if fsFdNonblockingForTask(owner, 1):
          badWriteCountValue = badWriteCountValue + 1'u64
          frame.rax = SysErrAgain
          return
        let channel = fsPipeWaitChannelForTask(owner, 1)
        if channel.isNil:
          badWriteCountValue = badWriteCountValue + 1'u64
          frame.rax = SysErrNoFd
          return
        frame.rip = frame.rip - 2'u64
        frame.rax = SysWrite
        taskBlockOnChannelInTrap(channel)
        return
      if err != fsOk:
        badWriteCountValue = badWriteCountValue + 1'u64
        fsErrorCountValue = fsErrorCountValue + 1'u64
        frame.rax = errnoForFs(err)
        return
      pipeWriteCountValue = pipeWriteCountValue + 1'u64
      writeCountValue = writeCountValue + 1'u64
      frame.rax = wrote
      return
    var wrote = 0'u64
    let err = fsWriteForTask(owner, 1, addr writeBounce[0], length, wrote)
    if err != fsOk:
      badWriteCountValue = badWriteCountValue + 1'u64
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    writeCountValue = writeCountValue + 1'u64
    frame.rax = wrote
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
    let options = frame.rdx and (WaitOptionStopped or WaitOptionNoHang)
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
    if childState == tsStopped and
        (options and WaitOptionStopped) != 0'u64:
      var stopStatus = 0'u64
      if taskPeekStoppedStatus(child, stopStatus):
        if copyToUser(statusVa, addr stopStatus, 8'u64) != uaOk:
          waitErrorCountValue = waitErrorCountValue + 1'u64
          badUserCopyCountValue = badUserCopyCountValue + 1'u64
          frame.rax = SysErrFault
          return
        taskMarkStoppedReported(child)
        waitCountValue = waitCountValue + 1'u64
        frame.rax = childId
        return
    if childState != tsDone:
      if childState == tsFree:
        waitErrorCountValue = waitErrorCountValue + 1'u64
        frame.rax = SysErrChild
        return
      if (options and WaitOptionNoHang) != 0'u64:
        frame.rax = 0'u64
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
    let pathVa = frame.rdi
    let argvVa = frame.rsi
    let argc = frame.rdx
    let cur = taskCurrentId()
    if argc > uint64(MaxElfArgc):
      spawnFaultCountValue = spawnFaultCountValue + 1'u64
      frame.rax = SysErrInval
      return
    var args: array[MaxElfArgc, ElfArg]
    let argErr = copyArgvFromUser(argvVa, argc, args)
    if argErr != 0'u64:
      spawnFaultCountValue = spawnFaultCountValue + 1'u64
      if argErr == SysErrFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = argErr
      return
    var pathBuf: array[MaxUserPathLen, uint8]
    var pathLen = 0'u64
    let pathErr = copyPathFromUser(pathVa, pathBuf, pathLen)
    if pathErr != uaOk:
      spawnFaultCountValue = spawnFaultCountValue + 1'u64
      if pathErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if pathErr == uaFault: SysErrFault else: SysErrInval
      return
    var spawnErr = 0'u64
    let pid = spawnPathForTask(cur, addr pathBuf[0], pathLen,
      cast[ptr UncheckedArray[ElfArg]](addr args[0]), int(argc), spawnErr)
    if pid == 0'u32:
      spawnFaultCountValue = spawnFaultCountValue + 1'u64
      frame.rax = spawnErr
      return
    spawnCountValue = spawnCountValue + 1'u64
    frame.rax = uint64(pid)
  of SysOpen:
    let pathVa = frame.rdi
    let flags = frame.rsi
    var pathBuf: array[MaxUserPathLen, uint8]
    var pathLen = 0'u64
    let pathErr = copyPathFromUser(pathVa, pathBuf, pathLen)
    if pathErr != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      if pathErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if pathErr == uaFault: SysErrFault else: SysErrInval
      return
    var fd = 0
    let err = fsOpenForTask(taskCurrentId(), addr pathBuf[0], pathLen, fd,
      flags)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    openCountValue = openCountValue + 1'u64
    frame.rax = uint64(fd)
  of SysRead:
    let fdVal = frame.rdi
    let bufVa = frame.rsi
    let reqLen = frame.rdx
    if fdVal >= uint64(MaxFdsPerTask):
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    let owner = taskCurrentId()
    var kind: FsFdKind
    var access: uint8
    if not fsFdInfoForTask(owner, int(fdVal), kind, access):
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    if kind == fdkTerminal:
      if not ttyCanRead(access):
        fsErrorCountValue = fsErrorCountValue + 1'u64
        frame.rax = SysErrNoFd
        return
      if reqLen == 0'u64:
        frame.rax = 0'u64
        return
      var want = reqLen
      if want > MaxUserReadBytes:
        want = MaxUserReadBytes
      var got = 0'u64
      var event = 0'u64
      var signalEvent = 0'u64
      let available = ttyPeekInput(addr readBounce[0], want, got, event,
        signalEvent)
      if signalEvent != 0'u64:
        broadcastTerminalSignal(signalEvent)
      if not available:
        if fsFdNonblockingForTask(owner, int(fdVal)):
          fsErrorCountValue = fsErrorCountValue + 1'u64
          frame.rax = SysErrAgain
          return
        # Rewind to int 0x80 so the read is retried after the input IRQ wakes us.
        frame.rip = frame.rip - 2'u64
        frame.rax = SysRead
        ttyInputWaitBlocked()
        taskBlockOnChannelInTrap(ttyInputWaitChannel())
        return
      if got == 0'u64:
        ttyConsumeInput(0'u64, event)
        consoleReadCountValue = consoleReadCountValue + 1'u64
        frame.rax = 0'u64
        return
      if copyToUser(bufVa, addr readBounce[0], got) != uaOk:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
        frame.rax = SysErrFault
        return
      ttyConsumeInput(got, event)
      consoleReadCountValue = consoleReadCountValue + 1'u64
      frame.rax = got
      return
    if kind == fdkPipe:
      var want = reqLen
      if want > MaxUserReadBytes:
        want = MaxUserReadBytes
      var got = 0'u64
      let err = fsPipePeekForTask(owner, int(fdVal), addr readBounce[0],
        want, got)
      if err == fsWouldBlock:
        if fsFdNonblockingForTask(owner, int(fdVal)):
          fsErrorCountValue = fsErrorCountValue + 1'u64
          frame.rax = SysErrAgain
          return
        let channel = fsPipeWaitChannelForTask(owner, int(fdVal))
        if channel.isNil:
          fsErrorCountValue = fsErrorCountValue + 1'u64
          frame.rax = SysErrNoFd
          return
        frame.rip = frame.rip - 2'u64
        frame.rax = SysRead
        taskBlockOnChannelInTrap(channel)
        return
      if err != fsOk:
        fsErrorCountValue = fsErrorCountValue + 1'u64
        frame.rax = errnoForFs(err)
        return
      if got > 0'u64:
        if copyToUser(bufVa, addr readBounce[0], got) != uaOk:
          badUserCopyCountValue = badUserCopyCountValue + 1'u64
          frame.rax = SysErrFault
          return
        discard fsPipeConsumeForTask(owner, int(fdVal), got)
      pipeReadCountValue = pipeReadCountValue + 1'u64
      frame.rax = got
      return
    var want = reqLen
    if want > MaxUserReadBytes:
      want = MaxUserReadBytes
    var got = 0'u64
    let err = fsReadForTask(owner, int(fdVal), addr readBounce[0],
      want, got)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    if got > 0'u64:
      if copyToUser(bufVa, addr readBounce[0], got) != uaOk:
        fsErrorCountValue = fsErrorCountValue + 1'u64
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
        discard fsRollbackForTask(owner, int(fdVal), got)
        frame.rax = SysErrFault
        return
    readCountValue = readCountValue + 1'u64
    frame.rax = got
  of SysClose:
    let fdVal = frame.rdi
    if fdVal >= uint64(MaxFdsPerTask):
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    let err = fsCloseForTask(taskCurrentId(), int(fdVal))
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    closeCountValue = closeCountValue + 1'u64
    frame.rax = 0'u64
  of SysStat:
    let pathVa = frame.rdi
    let statVa = frame.rsi
    var pathBuf: array[MaxUserPathLen, uint8]
    var pathLen = 0'u64
    let pathErr = copyPathFromUser(pathVa, pathBuf, pathLen)
    if pathErr != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      if pathErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if pathErr == uaFault: SysErrFault else: SysErrInval
      return
    var node = -1
    let resolveErr = fsResolveForTask(taskCurrentId(), addr pathBuf[0],
      pathLen, node)
    if resolveErr != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(resolveErr)
      return
    var stat: FsStat
    let statErr = fsNodeStat(node, stat)
    if statErr != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(statErr)
      return
    var wire: array[StatSize, uint8]
    encodeStatWire(stat, wire)
    if copyToUser(statVa, addr wire[0], uint64(StatSize)) != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = SysErrFault
      return
    statCountValue = statCountValue + 1'u64
    frame.rax = 0'u64
  of SysGetdents:
    let fdVal = frame.rdi
    let bufVa = frame.rsi
    let maxEntries = frame.rdx
    if fdVal >= uint64(MaxFdsPerTask):
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    var count = 0'u64
    let err = fsGetDentsForTask(taskCurrentId(), int(fdVal), addr dirBounce[0],
      maxEntries, count)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    if count > 0'u64:
      let bytes = count * uint64(DirEntrySize)
      if copyToUser(bufVa, addr dirBounce[0], bytes) != uaOk:
        fsErrorCountValue = fsErrorCountValue + 1'u64
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
        discard fsRollbackForTask(taskCurrentId(), int(fdVal), count)
        frame.rax = SysErrFault
        return
    dirReadCountValue = dirReadCountValue + 1'u64
    dirEntryCountValue = dirEntryCountValue + count
    frame.rax = count
  of SysChdir:
    let pathVa = frame.rdi
    var pathBuf: array[MaxUserPathLen, uint8]
    var pathLen = 0'u64
    let pathErr = copyPathFromUser(pathVa, pathBuf, pathLen)
    if pathErr != uaOk:
      if pathErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if pathErr == uaFault: SysErrFault else: SysErrInval
      return
    let err = fsChdirForTask(taskCurrentId(), addr pathBuf[0], pathLen)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    chdirCountValue = chdirCountValue + 1'u64
    frame.rax = 0'u64
  of SysGetcwd:
    let bufVa = frame.rdi
    let size = frame.rsi
    if size == 0'u64:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = SysErrInval
      return
    var cwdBuf: array[MaxFsPathBuffer + 2, uint8]
    let cap = if size > uint64(sizeof(cwdBuf)): uint64(sizeof(cwdBuf))
      else: size
    var outLen = 0'u64
    let err = fsGetCwdForTask(taskCurrentId(), addr cwdBuf[0], cap, outLen)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    if copyToUser(bufVa, addr cwdBuf[0], outLen + 1'u64) != uaOk:
      badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = SysErrFault
      return
    getcwdCountValue = getcwdCountValue + 1'u64
    frame.rax = outLen
  of SysFwrite:
    let fdVal = frame.rdi
    let bufVa = frame.rsi
    let reqLen = frame.rdx
    if fdVal >= uint64(MaxFdsPerTask) or reqLen > MaxUserWriteBytes:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = if reqLen > MaxUserWriteBytes: SysErrInval else: SysErrNoFd
      return
    if currentAddressSpaceRoot() != taskCurrentAspaceRoot():
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = SysErrFault
      return
    if reqLen > 0'u64 and
        copyFromUser(addr writeBounce[0], bufVa, reqLen) != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = SysErrFault
      return
    let owner = taskCurrentId()
    var kind: FsFdKind
    var access: uint8
    if not fsFdInfoForTask(owner, int(fdVal), kind, access):
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    if kind == fdkTerminal:
      if not ttyCanWrite(access):
        fsErrorCountValue = fsErrorCountValue + 1'u64
        frame.rax = SysErrNoFd
        return
    elif access != uint8(FsOpenWriteAccess) and
        access != uint8(FsOpenReadWriteAccess):
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    if kind == fdkTerminal:
      discard ttyWriteBytes(addr writeBounce[0], reqLen)
      fileWriteCountValue = fileWriteCountValue + 1'u64
      frame.rax = reqLen
      return
    if kind == fdkPipe:
      var wrote = 0'u64
      let err = fsPipeWriteForTask(owner, int(fdVal),
        addr writeBounce[0], reqLen, wrote)
      if err == fsWouldBlock:
        if fsFdNonblockingForTask(owner, int(fdVal)):
          fsErrorCountValue = fsErrorCountValue + 1'u64
          frame.rax = SysErrAgain
          return
        let channel = fsPipeWaitChannelForTask(owner, int(fdVal))
        if channel.isNil:
          fsErrorCountValue = fsErrorCountValue + 1'u64
          frame.rax = SysErrNoFd
          return
        frame.rip = frame.rip - 2'u64
        frame.rax = SysFwrite
        taskBlockOnChannelInTrap(channel)
        return
      if err != fsOk:
        fsErrorCountValue = fsErrorCountValue + 1'u64
        frame.rax = errnoForFs(err)
        return
      pipeWriteCountValue = pipeWriteCountValue + 1'u64
      fileWriteCountValue = fileWriteCountValue + 1'u64
      frame.rax = wrote
      return
    var wrote = 0'u64
    let err = fsWriteForTask(owner, int(fdVal),
      addr writeBounce[0], reqLen, wrote)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    fileWriteCountValue = fileWriteCountValue + 1'u64
    frame.rax = wrote
  of SysSeek:
    let fdVal = frame.rdi
    let offset = cast[int64](frame.rsi)
    let whence = frame.rdx
    if fdVal >= uint64(MaxFdsPerTask):
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    var newOff = 0'u64
    let err = fsSeekForTask(taskCurrentId(), int(fdVal), offset, whence,
      newOff)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    seekCountValue = seekCountValue + 1'u64
    frame.rax = newOff
  of SysMkdir:
    let pathVa = frame.rdi
    var pathBuf: array[MaxUserPathLen, uint8]
    var pathLen = 0'u64
    let pathErr = copyPathFromUser(pathVa, pathBuf, pathLen)
    if pathErr != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      if pathErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if pathErr == uaFault: SysErrFault else: SysErrInval
      return
    let err = fsMkdirForTask(taskCurrentId(), addr pathBuf[0], pathLen)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    mkdirCountValue = mkdirCountValue + 1'u64
    frame.rax = 0'u64
  of SysUnlink:
    let pathVa = frame.rdi
    var pathBuf: array[MaxUserPathLen, uint8]
    var pathLen = 0'u64
    let pathErr = copyPathFromUser(pathVa, pathBuf, pathLen)
    if pathErr != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      if pathErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if pathErr == uaFault: SysErrFault else: SysErrInval
      return
    let err = fsUnlinkForTask(taskCurrentId(), addr pathBuf[0], pathLen)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    unlinkCountValue = unlinkCountValue + 1'u64
    frame.rax = 0'u64
  of SysRename:
    var oldBuf: array[MaxUserPathLen, uint8]
    var newBuf: array[MaxUserPathLen, uint8]
    var oldLen = 0'u64
    var newLen = 0'u64
    let oldErr = copyPathFromUser(frame.rdi, oldBuf, oldLen)
    if oldErr != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      if oldErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if oldErr == uaFault: SysErrFault else: SysErrInval
      return
    let newErr = copyPathFromUser(frame.rsi, newBuf, newLen)
    if newErr != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      if newErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if newErr == uaFault: SysErrFault else: SysErrInval
      return
    let err = fsRenameForTask(taskCurrentId(), addr oldBuf[0], oldLen,
      addr newBuf[0], newLen)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    renameCountValue = renameCountValue + 1'u64
    frame.rax = 0'u64
  of SysRmdir:
    var pathBuf: array[MaxUserPathLen, uint8]
    var pathLen = 0'u64
    let pathErr = copyPathFromUser(frame.rdi, pathBuf, pathLen)
    if pathErr != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      if pathErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if pathErr == uaFault: SysErrFault else: SysErrInval
      return
    let err = fsRmdirForTask(taskCurrentId(), addr pathBuf[0], pathLen)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    rmdirCountValue = rmdirCountValue + 1'u64
    frame.rax = 0'u64
  of SysSymlink:
    var targetBuf: array[MaxUserPathLen, uint8]
    var linkBuf: array[MaxUserPathLen, uint8]
    var targetLen = 0'u64
    var linkLen = 0'u64
    let targetErr = copyPathFromUser(frame.rdi, targetBuf, targetLen)
    if targetErr != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      if targetErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if targetErr == uaFault: SysErrFault else: SysErrInval
      return
    let linkErr = copyPathFromUser(frame.rsi, linkBuf, linkLen)
    if linkErr != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      if linkErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if linkErr == uaFault: SysErrFault else: SysErrInval
      return
    let err = fsSymlinkForTask(taskCurrentId(), addr targetBuf[0], targetLen,
      addr linkBuf[0], linkLen)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    symlinkCountValue = symlinkCountValue + 1'u64
    frame.rax = 0'u64
  of SysReadlink:
    var pathBuf: array[MaxUserPathLen, uint8]
    var pathLen = 0'u64
    let pathErr = copyPathFromUser(frame.rdi, pathBuf, pathLen)
    if pathErr != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      if pathErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if pathErr == uaFault: SysErrFault else: SysErrInval
      return
    let size = frame.rdx
    if size == 0'u64:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = SysErrInval
      return
    var linkBuf: array[MaxUserPathLen, uint8]
    let cap = if size > uint64(MaxUserPathLen): uint64(MaxUserPathLen)
      else: size
    var got = 0'u64
    let err = fsReadlinkForTask(taskCurrentId(), addr pathBuf[0], pathLen,
      addr linkBuf[0], cap, got)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    if got > 0'u64:
      if copyToUser(frame.rsi, addr linkBuf[0], got) != uaOk:
        fsErrorCountValue = fsErrorCountValue + 1'u64
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
        frame.rax = SysErrFault
        return
    readlinkCountValue = readlinkCountValue + 1'u64
    frame.rax = got
  of SysLstat:
    var pathBuf: array[MaxUserPathLen, uint8]
    var pathLen = 0'u64
    let pathErr = copyPathFromUser(frame.rdi, pathBuf, pathLen)
    if pathErr != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      if pathErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if pathErr == uaFault: SysErrFault else: SysErrInval
      return
    var stat: FsStat
    let statErr = fsLstatForTask(taskCurrentId(), addr pathBuf[0], pathLen,
      stat)
    if statErr != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(statErr)
      return
    var wire: array[StatSize, uint8]
    encodeStatWire(stat, wire)
    if copyToUser(frame.rsi, addr wire[0], uint64(StatSize)) != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = SysErrFault
      return
    lstatCountValue = lstatCountValue + 1'u64
    frame.rax = 0'u64
  of SysLink:
    var oldBuf: array[MaxUserPathLen, uint8]
    var newBuf: array[MaxUserPathLen, uint8]
    var oldLen = 0'u64
    var newLen = 0'u64
    let oldErr = copyPathFromUser(frame.rdi, oldBuf, oldLen)
    if oldErr != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      if oldErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if oldErr == uaFault: SysErrFault else: SysErrInval
      return
    let newErr = copyPathFromUser(frame.rsi, newBuf, newLen)
    if newErr != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      if newErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if newErr == uaFault: SysErrFault else: SysErrInval
      return
    let err = fsLinkForTask(taskCurrentId(), addr oldBuf[0], oldLen,
      addr newBuf[0], newLen)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    linkCountValue = linkCountValue + 1'u64
    frame.rax = 0'u64
  of SysChmod:
    var pathBuf: array[MaxUserPathLen, uint8]
    var pathLen = 0'u64
    let pathErr = copyPathFromUser(frame.rdi, pathBuf, pathLen)
    if pathErr != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      if pathErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if pathErr == uaFault: SysErrFault else: SysErrInval
      return
    let err = fsChmodForTask(taskCurrentId(), addr pathBuf[0], pathLen,
      frame.rsi)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    chmodCountValue = chmodCountValue + 1'u64
    frame.rax = 0'u64
  of SysChown:
    var pathBuf: array[MaxUserPathLen, uint8]
    var pathLen = 0'u64
    let pathErr = copyPathFromUser(frame.rdi, pathBuf, pathLen)
    if pathErr != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      if pathErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if pathErr == uaFault: SysErrFault else: SysErrInval
      return
    let err = fsChownForTask(taskCurrentId(), addr pathBuf[0], pathLen,
      frame.rsi, frame.rdx)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    chownCountValue = chownCountValue + 1'u64
    frame.rax = 0'u64
  of SysUtime:
    var pathBuf: array[MaxUserPathLen, uint8]
    var pathLen = 0'u64
    let pathErr = copyPathFromUser(frame.rdi, pathBuf, pathLen)
    if pathErr != uaOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      if pathErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if pathErr == uaFault: SysErrFault else: SysErrInval
      return
    var haveTimes = false
    var atime = 0'u64
    var mtime = 0'u64
    if frame.rsi != 0'u64:
      var times: array[16, uint8]
      if copyFromUser(addr times[0], frame.rsi, 16'u64) != uaOk:
        fsErrorCountValue = fsErrorCountValue + 1'u64
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
        frame.rax = SysErrFault
        return
      haveTimes = true
      for b in 0 ..< 8:
        atime = atime or (uint64(times[b]) shl (b * 8))
        mtime = mtime or (uint64(times[8 + b]) shl (b * 8))
    let err = fsUtimeForTask(taskCurrentId(), addr pathBuf[0], pathLen,
      haveTimes, atime, mtime)
    if err != fsOk:
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    utimeCountValue = utimeCountValue + 1'u64
    frame.rax = 0'u64
  of SysGetuid:
    getuidCountValue = getuidCountValue + 1'u64
    frame.rax = uint64(taskUid(taskCurrentId()))
  of SysGetgid:
    getgidCountValue = getgidCountValue + 1'u64
    frame.rax = uint64(taskGid(taskCurrentId()))
  of SysSetuid:
    let cur = taskCurrentId()
    let newUid = frame.rdi
    if newUid > uint64(high(uint32)):
      credentialErrorCountValue = credentialErrorCountValue + 1'u64
      frame.rax = SysErrInval
      return
    let curUid = taskUid(cur)
    if curUid != 0'u32 and uint32(newUid) != curUid:
      credentialErrorCountValue = credentialErrorCountValue + 1'u64
      frame.rax = SysErrPerm
      return
    if not taskSetUid(cur, uint32(newUid)):
      credentialErrorCountValue = credentialErrorCountValue + 1'u64
      frame.rax = SysErrPerm
      return
    setuidCountValue = setuidCountValue + 1'u64
    frame.rax = 0'u64
  of SysSetgid:
    let cur = taskCurrentId()
    let newGid = frame.rdi
    if newGid > uint64(high(uint32)):
      credentialErrorCountValue = credentialErrorCountValue + 1'u64
      frame.rax = SysErrInval
      return
    let curGid = taskGid(cur)
    if curGid != 0'u32 and uint32(newGid) != curGid:
      credentialErrorCountValue = credentialErrorCountValue + 1'u64
      frame.rax = SysErrPerm
      return
    if not taskSetGid(cur, uint32(newGid)):
      credentialErrorCountValue = credentialErrorCountValue + 1'u64
      frame.rax = SysErrPerm
      return
    setgidCountValue = setgidCountValue + 1'u64
    frame.rax = 0'u64
  of SysGetenv:
    let cur = taskCurrentId()
    var nameBuf: array[TaskEnvNameMax + 1, uint8]
    var nameLen = 0'u64
    let nameErr = copyEnvNameFromUser(frame.rdi, nameBuf, nameLen)
    if nameErr != 0'u64:
      envErrorCountValue = envErrorCountValue + 1'u64
      if nameErr == SysErrFault:
        envFaultCountValue = envFaultCountValue + 1'u64
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = nameErr
      return
    var valueBuf: array[TaskEnvValueMax + 1, uint8]
    var valueLen = 0'u64
    let getErr = taskEnvGet(cur, addr nameBuf[0], int(nameLen),
      addr valueBuf[0], frame.rdx, valueLen)
    if getErr != teOk:
      envErrorCountValue = envErrorCountValue + 1'u64
      case getErr
      of teNoEnt: frame.rax = SysErrNoEnt
      of teTooBig: frame.rax = SysErrRange
      else: frame.rax = SysErrInval
      return
    let cerr = copyToUser(frame.rsi, addr valueBuf[0], valueLen + 1'u64)
    if cerr != uaOk:
      envErrorCountValue = envErrorCountValue + 1'u64
      if cerr == uaFault:
        envFaultCountValue = envFaultCountValue + 1'u64
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if cerr == uaFault: SysErrFault else: SysErrInval
      return
    getenvCountValue = getenvCountValue + 1'u64
    frame.rax = valueLen
  of SysSetenv:
    let cur = taskCurrentId()
    let flags = frame.rdx
    if flags > 1'u64:
      envErrorCountValue = envErrorCountValue + 1'u64
      frame.rax = SysErrInval
      return
    var nameBuf: array[TaskEnvNameMax + 1, uint8]
    var nameLen = 0'u64
    let nameErr = copyEnvNameFromUser(frame.rdi, nameBuf, nameLen)
    if nameErr != 0'u64:
      envErrorCountValue = envErrorCountValue + 1'u64
      if nameErr == SysErrFault:
        envFaultCountValue = envFaultCountValue + 1'u64
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = nameErr
      return
    var valueBuf: array[TaskEnvValueMax + 1, uint8]
    var valueLen = 0'u64
    let valueErr = copyEnvValueFromUser(frame.rsi, valueBuf, valueLen)
    if valueErr != 0'u64:
      envErrorCountValue = envErrorCountValue + 1'u64
      if valueErr == SysErrFault:
        envFaultCountValue = envFaultCountValue + 1'u64
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = valueErr
      return
    let setErr = taskEnvSet(cur, addr nameBuf[0], int(nameLen),
      addr valueBuf[0], int(valueLen), flags == 1'u64)
    if setErr != teOk:
      envErrorCountValue = envErrorCountValue + 1'u64
      case setErr
      of teNoSpace: frame.rax = SysErrNoSpace
      else: frame.rax = SysErrInval
      return
    setenvCountValue = setenvCountValue + 1'u64
    frame.rax = 0'u64
  of SysUnsetenv:
    let cur = taskCurrentId()
    var nameBuf: array[TaskEnvNameMax + 1, uint8]
    var nameLen = 0'u64
    let nameErr = copyEnvNameFromUser(frame.rdi, nameBuf, nameLen)
    if nameErr != 0'u64:
      envErrorCountValue = envErrorCountValue + 1'u64
      if nameErr == SysErrFault:
        envFaultCountValue = envFaultCountValue + 1'u64
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = nameErr
      return
    let unsetErr = taskEnvUnset(cur, addr nameBuf[0], int(nameLen))
    if unsetErr != teOk and unsetErr != teNoEnt:
      envErrorCountValue = envErrorCountValue + 1'u64
      frame.rax = SysErrInval
      return
    unsetenvCountValue = unsetenvCountValue + 1'u64
    frame.rax = 0'u64
  of SysEnvEntry:
    let cur = taskCurrentId()
    let index = frame.rdi
    if index >= uint64(TaskEnvMaxVars):
      frame.rax = SysErrNoEnt
      return
    var entryBuf: array[TaskEnvEntryMax, uint8]
    var entryLen = 0'u64
    let entryErr = taskEnvEntry(cur, int(index), addr entryBuf[0],
      frame.rdx, entryLen)
    if entryErr != teOk:
      if entryErr == teNoEnt:
        frame.rax = SysErrNoEnt
      else:
        envErrorCountValue = envErrorCountValue + 1'u64
        frame.rax = if entryErr == teTooBig: SysErrRange else: SysErrInval
      return
    let cerr = copyToUser(frame.rsi, addr entryBuf[0], entryLen)
    if cerr != uaOk:
      envErrorCountValue = envErrorCountValue + 1'u64
      if cerr == uaFault:
        envFaultCountValue = envFaultCountValue + 1'u64
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if cerr == uaFault: SysErrFault else: SysErrInval
      return
    envEntryCountValue = envEntryCountValue + 1'u64
    frame.rax = entryLen
  of SysExec:
    let pathVa = frame.rdi
    let argvVa = frame.rsi
    let argc = frame.rdx
    let cur = taskCurrentId()
    if cur == 0'u32 or argc > uint64(MaxElfArgc):
      execFaultCountValue = execFaultCountValue + 1'u64
      frame.rax = SysErrInval
      return
    var args: array[MaxElfArgc, ElfArg]
    let argErr = copyArgvFromUser(argvVa, argc, args)
    if argErr != 0'u64:
      execFaultCountValue = execFaultCountValue + 1'u64
      if argErr == SysErrFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = argErr
      return
    var pathBuf: array[MaxUserPathLen, uint8]
    var pathLen = 0'u64
    let pathErr = copyPathFromUser(pathVa, pathBuf, pathLen)
    if pathErr != uaOk:
      execFaultCountValue = execFaultCountValue + 1'u64
      if pathErr == uaFault:
        badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = if pathErr == uaFault: SysErrFault else: SysErrInval
      return
    var execErr = 0'u64
    var res = loadElfPathForTask(cur, addr pathBuf[0], pathLen,
      cast[ptr UncheckedArray[ElfArg]](addr args[0]), int(argc), execErr)
    if execErr != 0'u64:
      execFaultCountValue = execFaultCountValue + 1'u64
      frame.rax = execErr
      return
    if not taskReplaceCurrentAddressSpace(res.aspace):
      discard destroyAddressSpace(res.aspace)
      execFaultCountValue = execFaultCountValue + 1'u64
      frame.rax = SysErrNoMem
      return
    discard fsCloseOnExecForTask(cur)
    rewriteExecFrame(frame, res.entry, res.initialRsp)
    taskResetCurrentFpuState()
    execCountValue = execCountValue + 1'u64
  of SysFork:
    let cur = taskCurrentId()
    if cur == 0'u32:
      forkFaultCountValue = forkFaultCountValue + 1'u64
      frame.rax = SysErrInval
      return
    var childId = 0'u32
    let outcome = taskForkCurrent(frame, childId)
    if outcome != tfoOk or childId == 0'u32:
      forkFaultCountValue = forkFaultCountValue + 1'u64
      frame.rax = if outcome == tfoInvalid: SysErrInval else: SysErrNoMem
      return
    forkCountValue = forkCountValue + 1'u64
    frame.rax = uint64(childId)
  of SysDup:
    let oldVal = frame.rdi
    if oldVal >= uint64(MaxFdsPerTask):
      dupFaultCountValue = dupFaultCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    var newFd = 0
    let err = fsDupForTask(taskCurrentId(), int(oldVal), newFd)
    if err != fsOk:
      dupFaultCountValue = dupFaultCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    dupCountValue = dupCountValue + 1'u64
    frame.rax = uint64(newFd)
  of SysDup2:
    let oldVal = frame.rdi
    let newVal = frame.rsi
    if oldVal >= uint64(MaxFdsPerTask) or newVal >= uint64(MaxFdsPerTask):
      dupFaultCountValue = dupFaultCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    let err = fsDup2ForTask(taskCurrentId(), int(oldVal), int(newVal))
    if err != fsOk:
      dupFaultCountValue = dupFaultCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    dup2CountValue = dup2CountValue + 1'u64
    frame.rax = newVal
  of SysPipe:
    let owner = taskCurrentId()
    let fdsVa = frame.rdi
    var readFd = -1
    var writeFd = -1
    let err = fsPipeForTask(owner, readFd, writeFd)
    if err != fsOk:
      pipeFaultCountValue = pipeFaultCountValue + 1'u64
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = errnoForFs(err)
      return
    var wire: array[2, uint64]
    wire[0] = uint64(readFd)
    wire[1] = uint64(writeFd)
    if copyToUser(fdsVa, cast[ptr uint8](addr wire[0]), 16'u64) != uaOk:
      discard fsCloseForTask(owner, readFd)
      discard fsCloseForTask(owner, writeFd)
      pipeFaultCountValue = pipeFaultCountValue + 1'u64
      badUserCopyCountValue = badUserCopyCountValue + 1'u64
      frame.rax = SysErrFault
      return
    pipeCountValue = pipeCountValue + 1'u64
    frame.rax = 0'u64
  of SysFcntl:
    let owner = taskCurrentId()
    let fdVal = frame.rdi
    let cmd = frame.rsi
    let arg = frame.rdx
    if fdVal >= uint64(MaxFdsPerTask):
      fcntlFaultCountValue = fcntlFaultCountValue + 1'u64
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    case cmd
    of FcntlDupFd, FcntlDupFdCloexec:
      if arg >= uint64(MaxFdsPerTask):
        fcntlFaultCountValue = fcntlFaultCountValue + 1'u64
        fsErrorCountValue = fsErrorCountValue + 1'u64
        frame.rax = SysErrInval
        return
      var newFd = -1
      let err = fsDupFromForTask(owner, int(fdVal), int(arg),
        cmd == FcntlDupFdCloexec, newFd)
      if err != fsOk:
        fcntlFaultCountValue = fcntlFaultCountValue + 1'u64
        fsErrorCountValue = fsErrorCountValue + 1'u64
        frame.rax = errnoForFs(err)
        return
      fcntlCountValue = fcntlCountValue + 1'u64
      dupCountValue = dupCountValue + 1'u64
      frame.rax = uint64(newFd)
    of FcntlGetFd:
      var flags = 0'u64
      let err = fsFdFlagsForTask(owner, int(fdVal), flags)
      if err != fsOk:
        fcntlFaultCountValue = fcntlFaultCountValue + 1'u64
        fsErrorCountValue = fsErrorCountValue + 1'u64
        frame.rax = errnoForFs(err)
        return
      fcntlCountValue = fcntlCountValue + 1'u64
      frame.rax = flags
    of FcntlSetFd:
      let err = fsSetFdFlagsForTask(owner, int(fdVal), arg)
      if err != fsOk:
        fcntlFaultCountValue = fcntlFaultCountValue + 1'u64
        fsErrorCountValue = fsErrorCountValue + 1'u64
        frame.rax = errnoForFs(err)
        return
      fcntlCountValue = fcntlCountValue + 1'u64
      frame.rax = 0'u64
    of FcntlGetFl:
      var flags = 0'u64
      let err = fsGetStatusFlagsForTask(owner, int(fdVal), flags)
      if err != fsOk:
        fcntlFaultCountValue = fcntlFaultCountValue + 1'u64
        fsErrorCountValue = fsErrorCountValue + 1'u64
        frame.rax = errnoForFs(err)
        return
      fcntlCountValue = fcntlCountValue + 1'u64
      frame.rax = flags
    of FcntlSetFl:
      let err = fsSetStatusFlagsForTask(owner, int(fdVal), arg)
      if err != fsOk:
        fcntlFaultCountValue = fcntlFaultCountValue + 1'u64
        fsErrorCountValue = fsErrorCountValue + 1'u64
        frame.rax = errnoForFs(err)
        return
      fcntlCountValue = fcntlCountValue + 1'u64
      frame.rax = 0'u64
    else:
      fcntlFaultCountValue = fcntlFaultCountValue + 1'u64
      fsErrorCountValue = fsErrorCountValue + 1'u64
      frame.rax = SysErrInval
  of SysTcgetattr:
    let owner = taskCurrentId()
    let fdVal = frame.rdi
    if fdVal >= uint64(MaxFdsPerTask):
      termiosFaultCountValue = termiosFaultCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    var kind: FsFdKind
    var access: uint8
    if not fsFdInfoForTask(owner, int(fdVal), kind, access):
      termiosFaultCountValue = termiosFaultCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    if kind != fdkTerminal:
      termiosFaultCountValue = termiosFaultCountValue + 1'u64
      frame.rax = SysErrNotTty
      return
    termiosCallCountValue = termiosCallCountValue + 1'u64
    frame.rax = ttyGetFlags()
  of SysTcsetattr:
    let owner = taskCurrentId()
    let fdVal = frame.rdi
    let flags = frame.rsi
    if fdVal >= uint64(MaxFdsPerTask):
      termiosFaultCountValue = termiosFaultCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    var kind: FsFdKind
    var access: uint8
    if not fsFdInfoForTask(owner, int(fdVal), kind, access):
      termiosFaultCountValue = termiosFaultCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    if kind != fdkTerminal:
      termiosFaultCountValue = termiosFaultCountValue + 1'u64
      frame.rax = SysErrNotTty
      return
    if not ttySetFlags(flags):
      termiosFaultCountValue = termiosFaultCountValue + 1'u64
      frame.rax = SysErrInval
      return
    termiosCallCountValue = termiosCallCountValue + 1'u64
    frame.rax = 0'u64
  of SysSignal:
    let sig = frame.rdi
    let action = frame.rsi
    if not taskSetSignalAction(sig, action):
      signalFaultCountValue = signalFaultCountValue + 1'u64
      frame.rax = SysErrInval
      return
    signalCallCountValue = signalCallCountValue + 1'u64
    frame.rax = 0'u64
  of SysKill:
    let pidVal = frame.rdi
    let sig = frame.rsi
    if not signalIsSupported(sig):
      signalFaultCountValue = signalFaultCountValue + 1'u64
      frame.rax = SysErrInval
      return
    let signedPid = cast[int64](pidVal)
    if signedPid == 0'i64:
      signalFaultCountValue = signalFaultCountValue + 1'u64
      frame.rax = SysErrSrch
      return
    if signedPid < 0'i64:
      let pgidVal = uint64(-signedPid)
      if pgidVal == 0'u64 or pgidVal >= uint64(MaxTasks):
        signalFaultCountValue = signalFaultCountValue + 1'u64
        frame.rax = SysErrSrch
        return
      let res = taskSendSignalToGroup(TaskId(pgidVal), sig)
      if not res.found:
        signalFaultCountValue = signalFaultCountValue + 1'u64
        frame.rax = SysErrSrch
        return
      killCallCountValue = killCallCountValue + 1'u64
      groupKillCountValue = groupKillCountValue + 1'u64
      signalsDeliveredCountValue = signalsDeliveredCountValue + res.queued
      signalsIgnoredCountValue = signalsIgnoredCountValue + res.ignored
      frame.rax = 0'u64
      return
    if pidVal >= uint64(MaxTasks):
      signalFaultCountValue = signalFaultCountValue + 1'u64
      frame.rax = SysErrSrch
      return
    case taskSendSignal(TaskId(pidVal), sig)
    of tsoQueued:
      killCallCountValue = killCallCountValue + 1'u64
      signalsDeliveredCountValue = signalsDeliveredCountValue + 1'u64
      frame.rax = 0'u64
    of tsoIgnored:
      killCallCountValue = killCallCountValue + 1'u64
      signalsIgnoredCountValue = signalsIgnoredCountValue + 1'u64
      frame.rax = 0'u64
    of tsoInvalid:
      signalFaultCountValue = signalFaultCountValue + 1'u64
      frame.rax = SysErrSrch
  of SysGetpid:
    getpidCallCountValue = getpidCallCountValue + 1'u64
    frame.rax = uint64(taskCurrentId())
  of SysSetpgid:
    let pidVal = frame.rdi
    let pgidVal = frame.rsi
    let caller = taskCurrentId()
    var target = caller
    if pidVal != 0'u64:
      if pidVal >= uint64(MaxTasks):
        setpgidFaultCountValue = setpgidFaultCountValue + 1'u64
        frame.rax = SysErrSrch
        return
      target = TaskId(pidVal)
    if pgidVal >= uint64(MaxTasks):
      setpgidFaultCountValue = setpgidFaultCountValue + 1'u64
      frame.rax = SysErrPerm
      return
    var newPgid: TaskId = 0'u32
    case taskSetPgid(caller, target, TaskId(pgidVal), newPgid)
    of tpgoOk:
      setpgidCallCountValue = setpgidCallCountValue + 1'u64
      frame.rax = 0'u64
    of tpgoNoSuch:
      setpgidFaultCountValue = setpgidFaultCountValue + 1'u64
      frame.rax = SysErrSrch
    of tpgoPerm:
      setpgidFaultCountValue = setpgidFaultCountValue + 1'u64
      frame.rax = SysErrPerm
  of SysGetpgid:
    let pidVal = frame.rdi
    let target = if pidVal == 0'u64: taskCurrentId()
      elif pidVal < uint64(MaxTasks): TaskId(pidVal)
      else: TaskId(0)
    var pgid: TaskId = 0'u32
    if not taskGetPgid(target, pgid):
      setpgidFaultCountValue = setpgidFaultCountValue + 1'u64
      frame.rax = SysErrSrch
      return
    getpgidCallCountValue = getpgidCallCountValue + 1'u64
    frame.rax = uint64(pgid)
  of SysSetsid:
    let caller = taskCurrentId()
    var sid: TaskId = 0'u32
    if not taskCreateSession(caller, sid):
      setsidFaultCountValue = setsidFaultCountValue + 1'u64
      frame.rax = SysErrPerm
      return
    setpgidCallCountValue = setpgidCallCountValue + 1'u64
    discard ttyAcquireControlling(sid, caller)
    setsidCallCountValue = setsidCallCountValue + 1'u64
    frame.rax = uint64(sid)
  of SysGetsid:
    let pidVal = frame.rdi
    let target = if pidVal == 0'u64: taskCurrentId()
      elif pidVal < uint64(MaxTasks): TaskId(pidVal)
      else: TaskId(0)
    var sid: TaskId = 0'u32
    if not taskGetSid(target, sid):
      setpgidFaultCountValue = setpgidFaultCountValue + 1'u64
      frame.rax = SysErrSrch
      return
    getsidCallCountValue = getsidCallCountValue + 1'u64
    frame.rax = uint64(sid)
  of SysTcgetpgrp:
    let owner = taskCurrentId()
    let fdVal = frame.rdi
    if fdVal >= uint64(MaxFdsPerTask):
      tcsetpgrpFaultCountValue = tcsetpgrpFaultCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    var kind: FsFdKind
    var access: uint8
    if not fsFdInfoForTask(owner, int(fdVal), kind, access):
      tcsetpgrpFaultCountValue = tcsetpgrpFaultCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    if kind != fdkTerminal:
      tcsetpgrpFaultCountValue = tcsetpgrpFaultCountValue + 1'u64
      frame.rax = SysErrNotTty
      return
    var callerSid: TaskId = 0'u32
    let ownerSid = ttySessionOwner()
    if not taskGetSid(owner, callerSid) or ownerSid == 0'u32 or
        callerSid != ownerSid:
      tcsetpgrpFaultCountValue = tcsetpgrpFaultCountValue + 1'u64
      frame.rax = SysErrPerm
      return
    tcgetpgrpCallCountValue = tcgetpgrpCallCountValue + 1'u64
    frame.rax = uint64(ttyForegroundPgrp())
  of SysTcsetpgrp:
    let owner = taskCurrentId()
    let fdVal = frame.rdi
    let pgidVal = frame.rsi
    if fdVal >= uint64(MaxFdsPerTask):
      tcsetpgrpFaultCountValue = tcsetpgrpFaultCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    var kind: FsFdKind
    var access: uint8
    if not fsFdInfoForTask(owner, int(fdVal), kind, access):
      tcsetpgrpFaultCountValue = tcsetpgrpFaultCountValue + 1'u64
      frame.rax = SysErrNoFd
      return
    if kind != fdkTerminal:
      tcsetpgrpFaultCountValue = tcsetpgrpFaultCountValue + 1'u64
      frame.rax = SysErrNotTty
      return
    var callerSid: TaskId = 0'u32
    let ownerSid = ttySessionOwner()
    if not taskGetSid(owner, callerSid) or ownerSid == 0'u32 or
        callerSid != ownerSid:
      tcsetpgrpFaultCountValue = tcsetpgrpFaultCountValue + 1'u64
      frame.rax = SysErrPerm
      return
    if pgidVal == 0'u64 or pgidVal >= uint64(MaxTasks) or
        not taskPgidLiveInSession(TaskId(pgidVal), ownerSid):
      tcsetpgrpFaultCountValue = tcsetpgrpFaultCountValue + 1'u64
      frame.rax = SysErrSrch
      return
    if not ttySetForegroundPgrp(TaskId(pgidVal)):
      tcsetpgrpFaultCountValue = tcsetpgrpFaultCountValue + 1'u64
      frame.rax = SysErrPerm
      return
    tcsetpgrpCallCountValue = tcsetpgrpCallCountValue + 1'u64
    frame.rax = 0'u64
  else:
    unknownSyscallCountValue = unknownSyscallCountValue + 1'u64
    frame.rax = SysErr

proc userFaultHook(frame: ptr ExceptionFrame, vector: int) {.nimcall.} =
  let vec = if vector >= 0 and vector < 32: vector else: 31
  var faultCr2 = 0'u64
  if vector == 14:
    faultCr2 = katanaReadCr2()
    if tryBreakCowFault(frame.errorCode, faultCr2) == crOk:
      return # instruction is retried through iretq with a private frame
  userFaultCountValue = userFaultCountValue + 1'u64
  faultCountByVector[vec] = faultCountByVector[vec] + 1'u64
  lastFaultVectorValue = uint64(vector)
  lastFaultRipValue = frame.rip
  if vector == 14:
    lastFaultCr2Value = faultCr2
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
  ## Install the syscall/fault hooks. Per-task FPU state is configured earlier
  ## by fpuInit()/tasksInit(). Safe to call once during normal boot; emits no
  ## output.
  if userModeReady:
    return
  setSyscallHandler(userSyscallDispatch)
  setUserFaultHook(userFaultHook)
  ttySetSignalHook(broadcastTerminalSignal)
  setTrapAuxHook(ttyDrainPendingEcho)
  userModeReady = true
