## Console shell and init self-test: input ring model, cwd path model,
## interrupt-driven COM1 input, `/bin/init` boot path, scripted transcript, and
## clean init exit/reap.

import ./memory
import ./exceptions
import ./fs
import ./fs2
import ./usermode
import ./consoleinput
import ./tty
import ./ioapic
import ./tasks
import ./scheduler
import ./serial

const
  KatanaShellTest {.intdefine.} = -1

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: SHELL FAIL: ")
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

proc resolveLit(owner: TaskId, s: static string, outNode: var int): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsResolveForTask(owner, addr buf[0], n, outNode)

proc chdirLit(owner: TaskId, s: static string): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsChdirForTask(owner, addr buf[0], n)

proc openLit(owner: TaskId, s: static string, outFd: var int): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsOpenForTask(owner, addr buf[0], n, outFd)

proc expectCwd(owner: TaskId, expected: static string) =
  var buf: array[MaxFsPathBuffer + 2, uint8]
  var outLen = 0'u64
  if fsGetCwdForTask(owner, addr buf[0], uint64(sizeof(buf)), outLen) != fsOk:
    fail("getcwd failed in cwd model")
  if outLen != uint64(expected.len):
    fail("cwd length mismatch")
  for i in 0 ..< expected.len:
    if buf[i] != uint8(ord(expected[i])):
      fail("cwd content mismatch")

proc testConsoleRing() =
  consoleInputResetForTest()
  for i in 0 ..< ConsoleRingSize:
    if not consoleInputInjectForTest(uint8(i and 0xFF)):
      fail("ring rejected byte before capacity")
  var audit = consoleInputAudit()
  if audit.ringHighWater != uint32(ConsoleRingSize):
    fail("ring high-water mismatch")
  if consoleInputInjectForTest(0'u8):
    fail("ring accepted byte past capacity")
  audit = consoleInputAudit()
  if audit.ringOverflows != 1'u64:
    fail("ring overflow count mismatch")
  for i in 0 ..< ConsoleRingSize:
    if consoleInputTakeForTest() != int(uint8(i and 0xFF)):
      fail("ring FIFO order mismatch")
  if consoleInputTakeForTest() != -1:
    fail("ring returned byte when empty")

  # Wrap-around: fill 100, drain 100, push 200, drain in order.
  consoleInputResetForTest()
  for i in 0 ..< 100:
    if not consoleInputInjectForTest(uint8(i)):
      fail("ring wrap prefill failed")
  for i in 0 ..< 100:
    if consoleInputTakeForTest() != i:
      fail("ring wrap predrain failed")
  for i in 0 ..< 200:
    if not consoleInputInjectForTest(uint8(i and 0xFF)):
      fail("ring wrap postfill failed")
  for i in 0 ..< 200:
    if consoleInputTakeForTest() != int(uint8(i and 0xFF)):
      fail("ring wrap order mismatch")

  # Peek must not consume; consume must advance only the requested bytes.
  consoleInputResetForTest()
  for b in ['a', 'b', 'c']:
    if not consoleInputInjectForTest(uint8(ord(b))):
      fail("ring peek setup failed")
  var peeked: array[4, uint8]
  var peekedN = 0'u64
  discard consoleInputPeek(addr peeked[0], 2'u64, peekedN)
  if peekedN != 2'u64 or peeked[0] != uint8(ord('a')) or
      peeked[1] != uint8(ord('b')):
    fail("ring peek content mismatch")
  consoleInputConsume(2'u64)
  if consoleInputTakeForTest() != int(ord('c')):
    fail("ring consume/peek interaction mismatch")
  if consoleInputTakeForTest() != -1:
    fail("ring not empty after peek/consume")
  consoleInputResetForTest()

proc testCwdModel() =
  let owner = TaskId(0)
  fsResetCwdForTask(owner)
  expectCwd(owner, "/")
  if chdirLit(owner, "data") != fsOk:
    fail("chdir relative failed")
  expectCwd(owner, "/data")
  var node = -999
  var st: FsStat
  if resolveLit(owner, "hello.txt", node) != fsOk:
    fail("relative resolve failed")
  if fsNodeStat(node, st) != fsOk or st.kind != fkFile or st.size != 17'u64:
    fail("relative resolve stat mismatch")
  if resolveLit(owner, "../bin/init", node) != fsOk:
    fail("dotdot resolve failed")
  if fsNodeStat(node, st) != fsOk or st.kind != fkFile or st.size == 0'u64:
    fail("dotdot resolve stat mismatch")
  if resolveLit(owner, "/data/hello.txt", node) != fsOk:
    fail("absolute resolve from cwd failed")
  if chdirLit(owner, "hello.txt") != fsNotDir:
    fail("chdir to file not ENOTDIR")
  expectCwd(owner, "/data")
  if chdirLit(owner, "missing") != fsNotFound:
    fail("chdir missing not ENOENT")
  if chdirLit(owner, "nested") != fsOk:
    fail("chdir nested failed")
  expectCwd(owner, "/data/nested")
  if resolveLit(owner, "deep.txt", node) != fsOk:
    fail("nested relative file resolve failed")
  if fsNodeStat(node, st) != fsOk or st.size != 5'u64:
    fail("nested relative file stat mismatch")
  if resolveLit(owner, "..", node) != fsOk:
    fail("nested dotdot resolve failed")
  var smallBuf: array[4, uint8]
  var outLen = 0'u64
  if fsGetCwdForTask(owner, addr smallBuf[0], 4'u64, outLen) != fsBadArgument:
    fail("short getcwd buffer not rejected")
  if chdirLit(owner, "../../../..") != fsOk:
    fail("root-clamped chdir failed")
  expectCwd(owner, "/")
  var fd = 0
  if openLit(owner, "data/hello.txt", fd) != fsOk or fd < 0 or
      fd >= MaxFdsPerTask:
    fail("cwd-relative open failed")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("cwd-relative open close failed")
  # Direct inheritance model: child task 1 inherits task 0's cwd.
  if chdirLit(owner, "data") != fsOk:
    fail("chdir before inherit failed")
  fsInheritCwdForTask(TaskId(1), owner)
  expectCwd(TaskId(1), "/data")
  fsResetCwdForTask(TaskId(1))
  expectCwd(TaskId(1), "/")
  fsResetCwdForTask(owner)
  expectCwd(owner, "/")

proc printSummary(rxBytes, rxIrqs, ringOverflows, waitBlocks, wakeups,
    consumed, chdirs, spawns, waits, fsErrors, execs, execFaults: uint64) =
  discard serial.writeString("SHELL: summary rxBytes=")
  writeU64(rxBytes)
  discard serial.writeString(" rxIrqs=")
  writeU64(rxIrqs)
  discard serial.writeString(" ringOverflows=")
  writeU64(ringOverflows)
  discard serial.writeString(" waitBlocks=")
  writeU64(waitBlocks)
  discard serial.writeString(" wakeups=")
  writeU64(wakeups)
  discard serial.writeString(" consumed=")
  writeU64(consumed)
  discard serial.writeString(" chdirs=")
  writeU64(chdirs)
  discard serial.writeString(" spawns=")
  writeU64(spawns)
  discard serial.writeString(" waits=")
  writeU64(waits)
  discard serial.writeString(" fsErrors=")
  writeU64(fsErrors)
  discard serial.writeString(" execs=")
  writeU64(execs)
  discard serial.writeString(" execFaults=")
  writeU64(execFaults)
  discard serial.writeString("\n")

proc runPositive() =
  if not userModeInitialized():
    fail("user mode not initialized")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt before shell tests")
  var framesBefore = freeFrameCount()
  let userBefore = userAuditSnapshot()

  testConsoleRing()
  testCwdModel()

  let mountErr = fsMountWritable()
  if mountErr != fsOk:
    fail("writable filesystem mount failed")
  framesBefore = freeFrameCount()
  if consoleInputInit() != ciOk:
    fail("console input initialization failed")
  ttyInit()
  consoleInputResetForTest()
  if not consoleInputReady():
    fail("console input not ready")
  var routePin = 0'u32
  if ioapicReady():
    routePin = ConsoleCom1Gsi - ioapicGsiBase()
    let low = ioapicReadRedirLow(routePin)
    if (low and (1'u32 shl 16)) != 0'u32:
      fail("console GSI left masked after init")
    if (low and 0xFF'u32) == 0'u32:
      fail("console GSI vector not programmed")
  else:
    fail("I/O APIC not ready after console init")

  if not schedSelectPolicy(spRoundRobin):
    fail("could not select round-robin policy for interactive shell")
  var initErr = 0'u64
  let shellId = spawnInitProcess("/bin/init", initErr)
  if shellId == 0'u32:
    fail("could not spawn /bin/init")
  if taskCount() != 2:
    fail("init spawn did not create exactly one task")

  while taskState(shellId) != tsDone:
    taskYield()
    if taskState(shellId) != tsDone:
      waitForInterrupt()

  var status = 0'u64
  if not taskReap(shellId, status):
    fail("could not reap init")
  if status != 0'u64:
    fail("init exit status not zero")
  if taskCount() != 1:
    fail("task table not clean after init reap")
  if freeFrameCount() != framesBefore:
    fail("shell test leaked frames")
  if fsOpenHandleCount() != 0:
    fail("shell test left open descriptors")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after shell tests")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared for boot task")
  expectCwd(TaskId(0), "/")

  let audit = consoleInputAudit()
  if audit.irqVector == 0'u8:
    fail("console IRQ vector not recorded")
  if audit.rxIrqs == 0'u64:
    fail("no console IRQ delivered")
  if audit.rxBytes == 0'u64:
    fail("no console bytes received")
  if audit.ringOverflows != 0'u64:
    fail("console ring overflowed during transcript")
  if audit.consumedBytes != audit.rxBytes:
    fail("console bytes not fully consumed")
  if audit.waitBlocks == 0'u64:
    fail("shell never blocked on console input")
  if audit.wakeups != audit.waitBlocks:
    fail("console wakeup count mismatch")
  if (ioapicReadRedirLow(routePin) and 0xFF'u32) !=
      uint32(audit.irqVector):
    fail("I/O APIC redirection vector mismatch")

  let userAfter = userAuditSnapshot()
  let chdirs = userAfter.chdirs - userBefore.chdirs
  let spawns = userAfter.spawns - userBefore.spawns
  let waits = userAfter.waits - userBefore.waits
  let fsErrors = userAfter.fsErrors - userBefore.fsErrors
  let fileWrites = userAfter.fileWrites - userBefore.fileWrites
  let mkdirs = userAfter.mkdirs - userBefore.mkdirs
  let unlinks = userAfter.unlinks - userBefore.unlinks
  let renames = userAfter.renames - userBefore.renames
  let rmdirs = userAfter.rmdirs - userBefore.rmdirs
  let symlinks = userAfter.symlinks - userBefore.symlinks
  let readlinks = userAfter.readlinks - userBefore.readlinks
  let links = userAfter.links - userBefore.links
  let execs = userAfter.execs - userBefore.execs
  let execFaults = userAfter.execFaults - userBefore.execFaults
  let chmods = userAfter.chmods - userBefore.chmods
  let chowns = userAfter.chowns - userBefore.chowns
  let utimes = userAfter.utimes - userBefore.utimes
  let getuids = userAfter.getuids - userBefore.getuids
  let getgids = userAfter.getgids - userBefore.getgids
  let getenvs = userAfter.getenvs - userBefore.getenvs
  let setenvs = userAfter.setenvs - userBefore.setenvs
  let unsetenvs = userAfter.unsetenvs - userBefore.unsetenvs
  let envEntries = userAfter.envEntries - userBefore.envEntries
  let envErrors = userAfter.envErrors - userBefore.envErrors

  var probeNode = -1
  var probeStat: FsStat
  if resolveLit(TaskId(0), "/bin/execprobe", probeNode) != fsOk or
      fsNodeStat(probeNode, probeStat) != fsOk or
      probeStat.kind != fkFile or probeStat.size == 0'u64:
    fail("archive execprobe stat failed")
  let probeSize = probeStat.size
  let probeBlocks = (probeSize + 511'u64) div 512'u64
  let expectedFileWrites = 2'u64 + (probeSize + 511'u64) div 512'u64

  if chdirs != 4'u64:
    fail("chdir audit mismatch")
  if spawns != 5'u64:
    fail("spawn audit mismatch")
  if waits != 5'u64:
    fail("wait audit mismatch")
  if fsErrors != 2'u64:
    fail("fs error audit mismatch")
  if fileWrites != expectedFileWrites:
    fail("file write audit mismatch")
  if mkdirs != 2'u64:
    fail("mkdir audit mismatch")
  if unlinks != 4'u64:
    fail("unlink audit mismatch")
  if renames != 1'u64:
    fail("rename audit mismatch")
  if rmdirs != 1'u64:
    fail("rmdir audit mismatch")
  if symlinks != 1'u64:
    fail("symlink audit mismatch")
  if readlinks != 1'u64:
    fail("readlink audit mismatch")
  if links != 1'u64:
    fail("hardlink audit mismatch")
  if execs != 1'u64:
    fail("exec success audit mismatch")
  if execFaults != 1'u64:
    fail("exec failure audit mismatch")
  if chmods != 1'u64 or chowns != 1'u64 or utimes != 1'u64:
    fail("metadata command audit mismatch")
  if getuids != 1'u64 or getgids != 1'u64:
    fail("credential query audit mismatch")
  if getenvs != 2'u64 or setenvs != 2'u64 or unsetenvs != 1'u64 or
      envEntries != 1'u64 or envErrors != 1'u64 or
      userAfter.envFaults != userBefore.envFaults:
    fail("shell environment audit mismatch")
  if userAfter.consoleReads <= userBefore.consoleReads:
    fail("console read audit did not advance")
  if userAfter.getcwds <= userBefore.getcwds:
    fail("getcwd audit did not advance")
  let f2a = fs2Audit()
  if f2a.usedBlocks != probeBlocks or f2a.liveEntries != 2:
    fail("fs2 shell state mismatch")
  if f2a.writes != 34'u64 + probeSize or f2a.creates != 6'u64 or
      f2a.unlinks != 4'u64 or f2a.renames != 1'u64 or
      f2a.rmdirs != 1'u64 or f2a.symlinks != 1'u64 or
      f2a.hardlinks != 1'u64 or f2a.chmods != 1'u64 or
      f2a.chowns != 1'u64 or f2a.utimes != 1'u64 or
      f2a.frees < 2'u64:
    fail("fs2 shell audit mismatch")

  discard serial.writeString("SHELL: model ok\n")
  printSummary(audit.rxBytes, audit.rxIrqs, audit.ringOverflows,
    audit.waitBlocks, audit.wakeups, audit.consumedBytes, chdirs, spawns,
    waits, fsErrors, execs, execFaults)
  discard serial.writeString("KATANA: SHELL OK\n")
  katanaHalt()

proc shellTestVariant*(): int =
  when KatanaShellTest >= 0:
    KatanaShellTest
  else:
    -1

proc runShellTest*(which: int) =
  case which
  of 1:
    runPositive()
  else:
    fail("bad shell test variant")
