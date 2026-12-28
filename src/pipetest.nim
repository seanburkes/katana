## Pipes and descriptor-control self-test: descriptor flags/fcntl model,
## bounded pipe rings, endpoint reference counts, fork inheritance, pipe-pool
## exhaustion, and the ring-3 /bin/pipeprobe fixture.

import ./memory
import ./exceptions
import ./fs
import ./fs2
import ./usermode
import ./tasks
import ./serial

const
  KatanaPipeTest {.intdefine.} = -1
  MaxWaitYields = 2_000_000

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: PIPE FAIL: ")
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

proc litBuf(dst: var array[128, uint8], s: static string): uint64 =
  for i in 0 ..< s.len:
    dst[i] = uint8(ord(s[i]))
  uint64(s.len)

proc mkdirStatic(owner: TaskId, s: static string): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsMkdirForTask(owner, addr buf[0], n)

proc unlinkStatic(owner: TaskId, s: static string): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsUnlinkForTask(owner, addr buf[0], n)

proc openStatic(owner: TaskId, s: static string, flags: uint64,
    outFd: var int): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsOpenForTask(owner, addr buf[0], n, outFd, flags)

proc expectWrite(owner: TaskId, fd: int, data: static string) =
  var buf: array[128, uint8]
  for i in 0 ..< data.len:
    buf[i] = uint8(ord(data[i]))
  var wrote = 0'u64
  if fsPipeWriteForTask(owner, fd, addr buf[0], uint64(data.len),
      wrote) != fsOk or wrote != uint64(data.len):
    fail("pipe model write failed")

proc expectPeek(owner: TaskId, fd: int, data: static string) =
  var buf: array[128, uint8]
  var got = 0'u64
  if fsPipePeekForTask(owner, fd, addr buf[0], uint64(data.len), got) !=
      fsOk or got != uint64(data.len):
    fail("pipe model peek length mismatch")
  for i in 0 ..< data.len:
    if buf[i] != uint8(ord(data[i])):
      fail("pipe model peek content mismatch")

proc expectCounts(handles, descs, pipes: int) =
  if fsOpenHandleCount() != handles or
      fsOpenDescriptionCount() != descs or
      fsOpenPipeCount() != pipes:
    fail("descriptor/pipe accounting mismatch")

proc testDescriptorFlagsAndFcntl() =
  let owner = TaskId(0)
  fsCloseAllForTask(owner)
  if not fsInitDefaultFdsForTask(owner):
    fail("default fd init failed")
  let mk = mkdirStatic(owner, "/work")
  if mk != fsOk and mk != fsExists:
    fail("mkdir /work failed for flags test")
  var fd = 0
  if openStatic(owner, "/work/flagmodel",
      FsOpenReadWriteAccess or FsOpenCreate or FsOpenTruncate or
      FsOpenCloexec or FsOpenNonblock, fd) != fsOk or fd != 3:
    fail("open with CLOEXEC/NONBLOCK failed")
  var flags = 0'u64
  if fsFdFlagsForTask(owner, fd, flags) != fsOk or
      flags != FdFlagCloexec:
    fail("open did not set FD_CLOEXEC slot flag")
  if fsGetStatusFlagsForTask(owner, fd, flags) != fsOk or
      flags != (FsOpenReadWriteAccess or FsOpenNonblock):
    fail("open did not set O_NONBLOCK status flag")
  if fsSetFdFlagsForTask(owner, fd, 0'u64) != fsOk:
    fail("clear FD_CLOEXEC failed")
  if fsFdFlagsForTask(owner, fd, flags) != fsOk or flags != 0'u64:
    fail("FD_CLOEXEC clear not visible")
  if fsSetFdFlagsForTask(owner, fd, FdFlagCloexec) != fsOk:
    fail("set FD_CLOEXEC failed")
  if fsSetFdFlagsForTask(owner, fd, 2'u64) != fsBadArgument:
    fail("unknown descriptor flag not rejected")
  if fsFdFlagsForTask(owner, fd, flags) != fsOk or
      flags != FdFlagCloexec:
    fail("invalid flag set changed slot flags")
  if fsSetStatusFlagsForTask(owner, fd,
      FsOpenReadWriteAccess or FsOpenNonblock) != fsOk:
    fail("F_SETFL preserve access/nonblock failed")
  if fsSetStatusFlagsForTask(owner, fd, FsOpenWriteAccess) !=
      fsBadArgument:
    fail("F_SETFL access change not rejected")
  if fsSetStatusFlagsForTask(owner, fd, 64'u64) != fsBadArgument:
    fail("F_SETFL unknown flag not rejected")
  if fsGetStatusFlagsForTask(owner, fd, flags) != fsOk or
      flags != (FsOpenReadWriteAccess or FsOpenNonblock):
    fail("rejected F_SETFL changed status flags")

  var dupFd = 0
  if fsDupForTask(owner, fd, dupFd) != fsOk or dupFd != 4:
    fail("dup failed for flag test")
  if fsFdFlagsForTask(owner, dupFd, flags) != fsOk or flags != 0'u64:
    fail("dup did not clear FD_CLOEXEC")
  var dupClo = 0
  if fsDupFromForTask(owner, fd, 5, true, dupClo) != fsOk or dupClo != 5:
    fail("F_DUPFD_CLOEXEC model failed")
  if fsFdFlagsForTask(owner, dupClo, flags) != fsOk or
      flags != FdFlagCloexec:
    fail("F_DUPFD_CLOEXEC did not set flag")
  var dupLow = 0
  if fsDupFromForTask(owner, fd, 2, false, dupLow) != fsOk or
      dupLow != 6:
    fail("F_DUPFD min fd selection failed")
  if fsDupFromForTask(owner, fd, MaxFdsPerTask, false, dupLow) !=
      fsBadArgument:
    fail("F_DUPFD out-of-range min not rejected")
  if fsDupFromForTask(owner, 99, 0, false, dupLow) != fsBadHandle:
    fail("F_DUPFD invalid oldfd not rejected")
  if fsSetFdFlagsForTask(owner, 6, FdFlagCloexec) != fsOk:
    fail("set flags on fd 6 failed")
  if fsDup2ForTask(owner, 4, 6) != fsOk:
    fail("dup2 replace failed in flag test")
  if fsFdFlagsForTask(owner, 6, flags) != fsOk or flags != 0'u64:
    fail("dup2 did not clear FD_CLOEXEC on target")
  if fsDup2ForTask(owner, 3, 3) != fsOk:
    fail("dup2 self no-op failed in flag test")
  if fsFdFlagsForTask(owner, 3, flags) != fsOk or
      flags != FdFlagCloexec:
    fail("dup2 self changed descriptor flags")
  var kind: FsFdKind
  var access: uint8
  if not fsFdInfoForTask(owner, 3, kind, access) or kind != fdkFile:
    fail("flag model lost descriptor")
  fsCloseAllForTask(owner)
  if unlinkStatic(owner, "/work/flagmodel") != fsOk:
    fail("unlink flagmodel failed")
  expectCounts(0, 0, 0)

proc testCloseOnExec() =
  let owner = TaskId(0)
  fsCloseAllForTask(owner)
  if not fsInitDefaultFdsForTask(owner):
    fail("default fd init failed for cloexec")
  var fd0 = 0
  var fd1 = 0
  if openStatic(owner, "/work/cloexecmodel",
      FsOpenReadWriteAccess or FsOpenCreate or FsOpenTruncate or
      FsOpenCloexec, fd0) != fsOk or fd0 != 3:
    fail("open cloexec file failed")
  if openStatic(owner, "/work/cloexecmodel", FsOpenReadWriteAccess,
      fd1) != fsOk or fd1 != 4:
    fail("open second descriptor to cloexec file failed")
  if fsSetFdFlagsForTask(owner, fd0, FdFlagCloexec) != fsOk or
      fsSetFdFlagsForTask(owner, fd1, 0'u64) != fsOk:
    fail("set cloexec flags failed")
  if fsCloseOnExecForTask(owner) != 1:
    fail("close-on-exec close count mismatch")
  var kind: FsFdKind
  var access: uint8
  if fsFdInfoForTask(owner, fd0, kind, access):
    fail("close-on-exec left cloexec fd open")
  if not fsFdInfoForTask(owner, fd1, kind, access) or kind != fdkFile:
    fail("close-on-exec closed non-cloexec fd")
  if fsCloseForTask(owner, fd1) != fsOk:
    fail("cleanup non-cloexec fd failed")
  if unlinkStatic(owner, "/work/cloexecmodel") != fsOk:
    fail("unlink cloexecmodel failed")
  fsCloseAllForTask(owner)
  expectCounts(0, 0, 0)

proc testPipeRingModel() =
  let owner = TaskId(0)
  fsCloseAllForTask(owner)
  if not fsInitDefaultFdsForTask(owner):
    fail("default fd init failed for pipe model")
  var r = -1
  var w = -1
  if fsPipeForTask(owner, r, w) != fsOk or r != 3 or w != 4:
    fail("pipe allocation did not use lowest fds")
  expectCounts(5, 5, 1)
  var kind: FsFdKind
  var access: uint8
  if not fsFdInfoForTask(owner, r, kind, access) or
      kind != fdkPipe or access != 0'u8:
    fail("pipe read descriptor info mismatch")
  if not fsFdInfoForTask(owner, w, kind, access) or
      kind != fdkPipe or access != 1'u8:
    fail("pipe write descriptor info mismatch")

  var got = 0'u64
  var small: array[8, uint8]
  if fsPipePeekForTask(owner, r, addr small[0], 4'u64, got) !=
      fsWouldBlock or got != 0'u64:
    fail("empty pipe peek not would-block")
  expectWrite(owner, w, "12345")
  expectPeek(owner, r, "12345")
  if fsPipePeekForTask(owner, r, addr small[0], 3'u64, got) != fsOk or
      got != 3'u64:
    fail("pipe peek length mismatch")
  expectPeek(owner, r, "12345")
  if fsPipeConsumeForTask(owner, r, 3'u64) != fsOk:
    fail("pipe consume failed")
  expectPeek(owner, r, "45")
  if fsPipeConsumeForTask(owner, r, 2'u64) != fsOk:
    fail("pipe consume rest failed")
  if fsPipePeekForTask(owner, r, addr small[0], 4'u64, got) !=
      fsWouldBlock:
    fail("drained pipe not would-block")
  if fsPipeConsumeForTask(owner, r, 1'u64) != fsBadArgument:
    fail("pipe over-consume not rejected")

  if fsCloseForTask(owner, w) != fsOk:
    fail("close pipe writer failed")
  if fsPipePeekForTask(owner, r, addr small[0], 4'u64, got) != fsOk or
      got != 0'u64:
    fail("closed writer did not yield EOF")
  if fsCloseForTask(owner, r) != fsOk:
    fail("close pipe reader failed")
  expectCounts(3, 3, 0)

  # Broken pipe after last reader close.
  if fsPipeForTask(owner, r, w) != fsOk:
    fail("broken pipe create failed")
  if fsCloseForTask(owner, r) != fsOk:
    fail("close broken pipe reader failed")
  if fsPipeWriteForTask(owner, w, addr small[0], 1'u64, got) !=
      fsBrokenPipe or got != 0'u64:
    fail("write after reader close not broken pipe")
  if fsCloseForTask(owner, w) != fsOk:
    fail("close broken pipe writer failed")
  expectCounts(3, 3, 0)

  # Buffer capacity, partial write, ring wrap, and nonblocking would-block.
  var big: array[PipeBufferSize, uint8]
  for i in 0 ..< PipeBufferSize:
    big[i] = uint8(i and 0xFF)
  if fsPipeForTask(owner, r, w) != fsOk:
    fail("capacity pipe create failed")
  if fsPipeWriteForTask(owner, w, addr big[0],
      uint64(PipeBufferSize), got) != fsOk or
      got != uint64(PipeBufferSize):
    fail("full pipe write failed")
  if fsPipeWriteForTask(owner, w, addr big[0], 16'u64, got) !=
      fsWouldBlock or got != 0'u64:
    fail("full pipe write not would-block")
  if fsPipeConsumeForTask(owner, r, 100'u64) != fsOk:
    fail("partial pipe consume failed")
  if fsPipeWriteForTask(owner, w, addr big[100], 256'u64, got) != fsOk or
      got != 100'u64:
    fail("partial pipe write should fill available space")
  var wrapBuf: array[16, uint8]
  if fsPipePeekForTask(owner, r, addr wrapBuf[0], 16'u64, got) != fsOk or
      got != 16'u64:
    fail("wrap pipe peek failed")
  # After consuming 100, the head is at 100; next bytes are 100..115.
  for i in 0 ..< 16:
    if wrapBuf[i] != uint8((100 + i) and 0xFF):
      fail("pipe ring content mismatch")
  if fsCloseForTask(owner, r) != fsOk or
      fsCloseForTask(owner, w) != fsOk:
    fail("capacity pipe close failed")
  expectCounts(3, 3, 0)
  fsCloseAllForTask(owner)
  expectCounts(0, 0, 0)

proc testPipeDupForkAndPool() =
  let parent = TaskId(0)
  let child = TaskId(1)
  fsCloseAllForTask(parent)
  fsCloseAllForTask(child)
  if not fsInitDefaultFdsForTask(parent):
    fail("parent defaults failed for pipe fork")
  var r = -1
  var w = -1
  if fsPipeForTask(parent, r, w) != fsOk:
    fail("parent pipe create failed")
  if not fsForkForTask(child, parent):
    fail("fork descriptor table copy failed for pipe")
  expectCounts(10, 5, 1)
  if fsCloseForTask(parent, w) != fsOk:
    fail("parent write close failed")
  var got = 0'u64
  var buf: array[8, uint8]
  if fsPipePeekForTask(parent, r, addr buf[0], 4'u64, got) !=
      fsWouldBlock:
    fail("child write reference did not keep pipe open")
  if fsCloseForTask(child, w) != fsOk:
    fail("child write close failed")
  if fsPipePeekForTask(parent, r, addr buf[0], 4'u64, got) != fsOk or
      got != 0'u64:
    fail("last write close did not yield EOF")
  if fsCloseForTask(child, r) != fsOk or
      fsCloseForTask(parent, r) != fsOk:
    fail("pipe read closes failed")
  expectCounts(6, 3, 0)
  fsCloseAllForTask(parent)
  fsCloseAllForTask(child)
  expectCounts(0, 0, 0)

  # Fill descriptor slots first; a failed third pipe leaves state untouched.
  if not fsInitDefaultFdsForTask(parent):
    fail("defaults failed for pipe exhaustion")
  var p1r = -1
  var p1w = -1
  var p2r = -1
  var p2w = -1
  var p3r = -1
  var p3w = -1
  if fsPipeForTask(parent, p1r, p1w) != fsOk or
      fsPipeForTask(parent, p2r, p2w) != fsOk:
    fail("two pipes did not fit in 0..7 table")
  let handlesBefore = fsOpenHandleCount()
  let descsBefore = fsOpenDescriptionCount()
  let pipesBefore = fsOpenPipeCount()
  if fsPipeForTask(parent, p3r, p3w) != fsTooManyFiles:
    fail("full descriptor table accepted third pipe")
  if fsOpenHandleCount() != handlesBefore or
      fsOpenDescriptionCount() != descsBefore or
      fsOpenPipeCount() != pipesBefore:
    fail("failed pipe changed table accounting")
  fsCloseAllForTask(parent)
  expectCounts(0, 0, 0)

  # Fixed pipe-object pool exhaustion with no descriptor slots involved.
  for owner in 0 ..< 2:
    fsCloseAllForTask(TaskId(owner))
    var pr = -1
    var pw = -1
    for k in 0 ..< 4:
      if fsPipeForTask(TaskId(owner), pr, pw) != fsOk:
        fail("pipe pool fill failed")
  let fullHandles = fsOpenHandleCount()
  let fullDescs = fsOpenDescriptionCount()
  if fsOpenPipeCount() != MaxPipes:
    fail("pipe pool did not reach MaxPipes")
  var rr = -1
  var rw = -1
  if fsPipeForTask(TaskId(2), rr, rw) != fsTooManyFiles:
    fail("pipe creation past MaxPipes did not fail")
  if fsOpenHandleCount() != fullHandles or
      fsOpenDescriptionCount() != fullDescs or
      fsOpenPipeCount() != MaxPipes:
    fail("failed pipe pool allocation changed accounting")
  for owner in 0 ..< 2:
    fsCloseAllForTask(TaskId(owner))
  expectCounts(0, 0, 0)

proc waitAndReap(id: TaskId): uint64 =
  var spins = 0
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      fail("pipeprobe did not finish")
  if not taskReap(id, result):
    fail("could not reap pipeprobe")

proc runProbe() =
  let framesBefore = freeFrameCount()
  let before = userAuditSnapshot()
  var err = 0'u64
  let id = spawnInitProcess("/bin/pipeprobe", err)
  if id == 0'u32:
    fail("could not spawn /bin/pipeprobe")
  let status = waitAndReap(id)
  if status != 0'u64:
    discard serial.writeString("PIPE: probe status=")
    writeU64(status)
    discard serial.writeString("\n")
    fail("pipeprobe exited nonzero")
  let after = userAuditSnapshot()
  if after.pipes <= before.pipes:
    fail("pipe syscall audit did not advance")
  if after.pipeReads <= before.pipeReads:
    fail("pipe read audit did not advance")
  if after.pipeWrites <= before.pipeWrites:
    fail("pipe write audit did not advance")
  if after.pipeFaults <= before.pipeFaults:
    fail("pipe fault audit did not advance")
  if after.fcntls <= before.fcntls:
    fail("fcntl syscall audit did not advance")
  if after.fcntlFaults <= before.fcntlFaults:
    fail("fcntl fault audit did not advance")
  if after.forks < before.forks + 2'u64:
    fail("pipeprobe fork count too low")
  if after.waits < before.waits + 2'u64:
    fail("pipeprobe wait count too low")
  if after.execs < before.execs + 1'u64:
    fail("pipeprobe exec count too low")
  if taskCount() != 1:
    fail("pipe test left tasks behind")
  if fsOpenHandleCount() != 0 or fsOpenDescriptionCount() != 0 or
      fsOpenPipeCount() != 0:
    fail("pipeprobe leaked descriptors or pipes")
  if freeFrameCount() != framesBefore:
    fail("pipeprobe leaked frames")

proc printSummary(pipes, pipeReads, pipeWrites, pipeFaults, fcntls,
    fcntlFaults: uint64) =
  discard serial.writeString("PIPE: summary pipes=")
  writeU64(pipes)
  discard serial.writeString(" pipeReads=")
  writeU64(pipeReads)
  discard serial.writeString(" pipeWrites=")
  writeU64(pipeWrites)
  discard serial.writeString(" pipeFaults=")
  writeU64(pipeFaults)
  discard serial.writeString(" fcntls=")
  writeU64(fcntls)
  discard serial.writeString(" fcntlFaults=")
  writeU64(fcntlFaults)
  discard serial.writeString("\n")

proc runPositive() =
  let owner = TaskId(0)
  fsCloseAllForTask(owner)
  let before = userAuditSnapshot()
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt before pipe test")
  testDescriptorFlagsAndFcntl()
  testCloseOnExec()
  testPipeRingModel()
  testPipeDupForkAndPool()
  expectCounts(0, 0, 0)
  discard serial.writeString("PIPE: model ok\n")
  runProbe()
  let after = userAuditSnapshot()
  let pipes = after.pipes - before.pipes
  let pipeReads = after.pipeReads - before.pipeReads
  let pipeWrites = after.pipeWrites - before.pipeWrites
  let pipeFaults = after.pipeFaults - before.pipeFaults
  let fcntls = after.fcntls - before.fcntls
  let fcntlFaults = after.fcntlFaults - before.fcntlFaults
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after pipe test")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared after pipe test")
  printSummary(pipes, pipeReads, pipeWrites, pipeFaults, fcntls,
    fcntlFaults)
  discard serial.writeString("KATANA: PIPE OK\n")
  katanaHalt()

proc pipeTestVariant*(): int =
  when KatanaPipeTest >= 0:
    KatanaPipeTest
  else:
    -1

proc runPipeTest*(which: int) =
  if which != 1:
    fail("bad PIPE test variant")
  let mountErr = fsMountWritable()
  if mountErr != fsOk:
    fail("writable mount failed")
  if not fs2Mounted():
    fail("fs2Mounted false after mount")
  runPositive()
