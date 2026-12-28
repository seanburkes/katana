## User-mode foundation self-test: address-space isolation model, ring-3
## syscalls (write/yield/exit), per-task user fault containment, timer
## preemption of ring-3 tasks, stack canaries, and a negative canary variant.

import ./address
import ./exceptions
import ./memory
import ./paging
import ./serial
import ./tasks
import ./timer
import ./usermode

const
  KatanaUserTest {.intdefine.} = -1
  PreemptQuantumNs = 1_000_000'u64
  SpinWorkNs = 30_000_000'u64
  MaxWaitYields = 1_000_000

  ProbeMessageLen = 16
  SpinMessageLen = 16

var
  ProbeMessage: array[ProbeMessageLen, uint8] = [
    uint8('R'), uint8('I'), uint8('N'), uint8('G'), uint8('3'), uint8(':'),
    uint8(' '), uint8('p'), uint8('r'), uint8('o'), uint8('b'), uint8('e'),
    uint8(' '), uint8('o'), uint8('k'), uint8('\n')]
  SpinMessage1: array[SpinMessageLen, uint8] = [
    uint8('T'), uint8('1'), uint8(' '), uint8('s'), uint8('t'), uint8('a'),
    uint8('r'), uint8('t'), uint8('T'), uint8('1'), uint8(' '), uint8('d'),
    uint8('o'), uint8('n'), uint8('e'), uint8('\n')]
  SpinMessage2: array[SpinMessageLen, uint8] = [
    uint8('T'), uint8('2'), uint8(' '), uint8('s'), uint8('t'), uint8('a'),
    uint8('r'), uint8('t'), uint8('T'), uint8('2'), uint8(' '), uint8('d'),
    uint8('o'), uint8('n'), uint8('e'), uint8('\n')]
  userTestDone {.volatile.}: bool = false

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc userTestFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: USER FAIL: ")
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

proc setFrameWord(phys, value: uint64) =
  var virt = 0'u64
  if not physToVirt(phys, PageSize, virt):
    userTestFail("test frame is not HHDM mapped")
  cast[ptr uint64](virt)[] = value

proc userPerms(writable, executable: bool): PagePerms =
  PagePerms(writable: writable, executable: executable, user: true,
            cache: cpWriteBack)

proc waitTaskDone(id: TaskId, label: string) =
  var spins = 0
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      userTestFail(label)
  if currentAddressSpaceRoot() != pagingRootPhys():
    userTestFail("kernel root not restored after user task")

proc reapTask(id: TaskId, label: string): uint64 =
  if not taskReap(id, result):
    userTestFail(label)

proc testAddressSpaces() =
  let kernelRoot = pagingRootPhys()
  let framesBefore = freeFrameCount()
  var a, b: AddressSpace
  if createAddressSpace(a) != pgOk or createAddressSpace(b) != pgOk:
    userTestFail("could not create test address spaces")
  if a.rootPhys == 0'u64 or b.rootPhys == 0'u64 or
      a.rootPhys == b.rootPhys or a.rootPhys == kernelRoot or
      b.rootPhys == kernelRoot:
    userTestFail("address space roots are not distinct")
  if currentAddressSpaceRoot() != kernelRoot:
    userTestFail("address-space creation changed CR3")
  let va = UserAddressSpaceBase + 0x10000'u64
  let frameA = allocFrame()
  let frameB = allocFrame()
  if frameA == 0'u64 or frameB == 0'u64:
    userTestFail("could not allocate isolation test frames")
  setFrameWord(frameA, 0xAAAA0000AAAA0000'u64)
  setFrameWord(frameB, 0xBBBB0000BBBB0000'u64)
  let perms = userPerms(true, false)
  if mapAddressSpacePage(a, va, frameA, perms) != pgOk or
      mapAddressSpacePage(b, va, frameB, perms) != pgOk:
    userTestFail("user mapping failed in one address space")
  if mapAddressSpacePage(a, va, frameA, perms) != pgAlreadyMapped:
    userTestFail("duplicate user mapping was accepted")
  if mapAddressSpacePage(a, UserAddressSpaceBase - PageSize,
      frameA, perms) != pgUserAddressRange:
    userTestFail("mapping outside the user arena was accepted")

  var pa, flags: uint64
  if not lookupAddressSpacePage(a, va, pa, flags) or pa != frameA or
      (flags and FlagUser) == 0'u64:
    userTestFail("address space A lookup mismatch")
  if not lookupAddressSpacePage(b, va, pa, flags) or pa != frameB or
      (flags and FlagUser) == 0'u64:
    userTestFail("address space B lookup mismatch")
  if lookupPage(va, pa, flags):
    userTestFail("user VA leaked into the kernel root")

  if switchAddressSpace(a.rootPhys) != pgOk or
      currentAddressSpaceRoot() != a.rootPhys:
    userTestFail("switch to address space A failed")
  if cast[ptr uint64](va)[] != 0xAAAA0000AAAA0000'u64:
    userTestFail("address space A content mismatch")
  if invalidateRange(va, PageSize) != pgOk:
    userTestFail("invalidateRange rejected an aligned page")
  if cast[ptr uint64](va)[] != 0xAAAA0000AAAA0000'u64:
    userTestFail("TLB refill after invalidateRange failed")
  if invalidateRange(va + 1'u64, PageSize) != pgUnaligned or
      invalidateRange(va, 0'u64) != pgInvalidSize:
    userTestFail("invalidateRange accepted an invalid range")

  if switchAddressSpace(b.rootPhys) != pgOk or
      currentAddressSpaceRoot() != b.rootPhys:
    userTestFail("switch to address space B failed")
  if cast[ptr uint64](va)[] != 0xBBBB0000BBBB0000'u64:
    userTestFail("address space B content mismatch")

  let beforeActiveDestroy = destroyAddressSpace(b)
  if beforeActiveDestroy != pgAddressSpaceActive:
    userTestFail("destroying the active address space was accepted")

  if switchAddressSpace(kernelRoot) != pgOk or
      currentAddressSpaceRoot() != kernelRoot:
    userTestFail("switch back to kernel root failed")
  if destroyAddressSpace(a) != pgOk or destroyAddressSpace(b) != pgOk:
    userTestFail("address space destruction failed")
  if a.rootPhys != 0'u64 or b.rootPhys != 0'u64:
    userTestFail("destroyed address spaces kept a root")
  if freeFrameCount() != framesBefore:
    userTestFail("address space teardown leaked frames")

proc runProbe() =
  let framesBefore = freeFrameCount()
  let before = userAuditSnapshot()
  let image = userImageProbe()
  const probeLen = uint64(ProbeMessageLen)
  let id = userCreateTask(image,
    cast[pointer](unsafeAddr ProbeMessage[0]), probeLen)
  if id == 0'u32:
    userTestFail("could not spawn ring-3 probe")
  waitTaskDone(id, "ring-3 probe did not exit")
  let after = userAuditSnapshot()
  if after.syscalls < before.syscalls + 3'u64:
    userTestFail("probe did not issue at least three syscalls")
  if after.writes < before.writes + 1'u64:
    userTestFail("probe write syscall was not observed")
  if after.yields < before.yields + 1'u64:
    userTestFail("probe yield syscall was not observed")
  if after.exits < before.exits + 1'u64:
    userTestFail("probe exit syscall was not observed")
  if after.badWrites != before.badWrites:
    userTestFail("probe write was rejected")
  if after.userFaults != before.userFaults:
    userTestFail("probe faulted unexpectedly")
  if freeFrameCount() != framesBefore:
    userTestFail("probe teardown leaked frames")
  if reapTask(id, "could not reap probe task") != 0'u64:
    userTestFail("probe exit status was not zero")

proc expectUserFault(image: UserImage, expectedVector: int, label: string) =
  let framesBefore = freeFrameCount()
  let before = userAuditSnapshot()
  let id = userCreateTask(image)
  if id == 0'u32:
    userTestFail(label)
  waitTaskDone(id, label)
  let after = userAuditSnapshot()
  if after.userFaults != before.userFaults + 1'u64:
    userTestFail(label)
  if after.lastFaultVector != uint64(expectedVector):
    userTestFail(label)
  if after.faultCounts[expectedVector] !=
      before.faultCounts[expectedVector] + 1'u64:
    userTestFail(label)
  if after.lastFaultRip < UserCodeVa or
      after.lastFaultRip >= UserCodeVa + PageSize:
    userTestFail(label)
  if freeFrameCount() != framesBefore:
    userTestFail("user fault teardown leaked frames")
  let status = reapTask(id, "could not reap faulted task")
  if (status and FaultExitTag) == 0'u64 or
      int(status and 0x7FFF'u64) != expectedVector:
    userTestFail("faulted task exit status tag mismatch")

proc testUserFaults() =
  let baseline = userAuditSnapshot()
  expectUserFault(userImageFaultKernel(), 14, "kernel-read user fault failed")
  expectUserFault(userImageFaultCode(), 14, "code-write user fault failed")
  expectUserFault(userImageFaultUnmapped(), 14, "unmapped-read user fault failed")
  expectUserFault(userImageFaultPriv(), 13, "privileged-instruction user fault failed")
  expectUserFault(userImageFaultFp(), 7, "FP-instruction user fault failed")
  let after = userAuditSnapshot()
  if after.userFaults != baseline.userFaults + 5'u64:
    userTestFail("user fault total mismatch")
  if after.faultCounts[14] != baseline.faultCounts[14] + 3'u64 or
      after.faultCounts[13] != baseline.faultCounts[13] + 1'u64 or
      after.faultCounts[7] != baseline.faultCounts[7] + 1'u64:
    userTestFail("per-vector user fault counts mismatch")

proc testUserPreemption() =
  let hz = tscHz()
  if hz == 0'u64:
    userTestFail("TSC rate is zero")
  let ticks = (hz * SpinWorkNs) div 1_000_000_000'u64
  let framesBefore = freeFrameCount()
  let auditBefore = taskAuditSnapshot()
  let userBefore = userAuditSnapshot()
  if not taskEnablePreemption(PreemptQuantumNs):
    userTestFail("could not enable preemption for user tasks")
  const spinLen = uint64(SpinMessageLen)
  let id1 = userCreateTask(userImageSpin(),
    cast[pointer](unsafeAddr SpinMessage1[0]), spinLen, ticks)
  let id2 = userCreateTask(userImageSpin(),
    cast[pointer](unsafeAddr SpinMessage2[0]), spinLen, ticks)
  if id1 == 0'u32 or id2 == 0'u32:
    userTestFail("could not spawn ring-3 spinner tasks")
  var spins = 0
  while taskState(id1) != tsDone or taskState(id2) != tsDone:
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      userTestFail("ring-3 spinner tasks did not finish")
  if not taskDisablePreemption():
    userTestFail("preemption was not active before disable")
  let auditAfter = taskAuditSnapshot()
  let userAfter = userAuditSnapshot()
  if auditAfter.preemptSwitches <= auditBefore.preemptSwitches:
    userTestFail("timer did not preempt a ring-3 task")
  if auditAfter.preemptTicks <= auditBefore.preemptTicks:
    userTestFail("scheduler tick did not run during ring-3 execution")
  if userAfter.writes < userBefore.writes + 4'u64:
    userTestFail("spinner tasks did not issue all start/done writes")
  if userAfter.exits < userBefore.exits + 2'u64:
    userTestFail("spinner tasks did not exit through the syscall")
  if currentAddressSpaceRoot() != pagingRootPhys():
    userTestFail("kernel root not restored after preempted user tasks")
  if freeFrameCount() != framesBefore:
    userTestFail("preempted user task teardown leaked frames")
  if reapTask(id1, "could not reap spinner 1") != 0'u64 or
      reapTask(id2, "could not reap spinner 2") != 0'u64:
    userTestFail("spinner exit status was not zero")

proc printSummary() =
  let audit = userAuditSnapshot()
  discard serial.writeString("USER: syscalls=")
  writeU64(audit.syscalls)
  discard serial.writeString(" writes=")
  writeU64(audit.writes)
  discard serial.writeString(" yields=")
  writeU64(audit.yields)
  discard serial.writeString(" exits=")
  writeU64(audit.exits)
  discard serial.writeString(" faults=")
  writeU64(audit.userFaults)
  discard serial.writeString(" pf=")
  writeU64(audit.faultCounts[14])
  discard serial.writeString(" gp=")
  writeU64(audit.faultCounts[13])
  discard serial.writeString(" nm=")
  writeU64(audit.faultCounts[7])
  discard serial.writeString("\n")

proc runUserSelfTest() =
  if not userModeInitialized():
    userTestFail("user mode was not initialized")
  if not userNoFpEnforced():
    userTestFail("CR0.TS is not set")
  if idtGateDpl(int(SyscallVector)) != 3 or
      not idtGatePresent(int(SyscallVector)):
    userTestFail("syscall gate is not present at DPL 3")
  if idtGateDpl(int(TimerVector)) != 0:
    userTestFail("timer gate is not DPL 0")
  if registerIrqHandler(int(SyscallVector), nil):
    userTestFail("syscall vector accepted an IRQ handler")
  if not taskAllStackCanariesIntact():
    userTestFail("stack canary corrupt before tests")
  if currentAddressSpaceRoot() != pagingRootPhys():
    userTestFail("boot task is not on the kernel root")

  testAddressSpaces()
  runProbe()
  testUserFaults()
  testUserPreemption()

  if not taskAllStackCanariesIntact():
    userTestFail("stack canary corrupt after tests")
  if tssRsp0() != 0'u64:
    userTestFail("TSS rsp0 was not cleared for the boot task")
  printSummary()
  discard serial.writeString("KATANA: USER OK\n")
  katanaHalt()

proc canaryWorker(arg: pointer) {.nimcall.} =
  discard arg
  taskCorruptOwnCanaryForTest()
  taskYield()

proc runUserCanaryNegative() =
  if userTestDone:
    return
  userTestDone = true
  let id = taskSpawn(canaryWorker, nil)
  if id == 0'u32:
    userTestFail("could not spawn canary test task")
  var spins = 0
  while spins < MaxWaitYields:
    taskYield()
    inc spins
  userTestFail("canary corruption was not detected")

proc userTestVariant*(): int =
  when KatanaUserTest >= 0:
    KatanaUserTest
  else:
    -1

proc runUserTest*(which: int) =
  case which
  of 1:
    runUserSelfTest()
  of 2:
    runUserCanaryNegative()
  else:
    userTestFail("bad user test variant")
