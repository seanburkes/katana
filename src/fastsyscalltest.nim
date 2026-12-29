## Fast SYSCALL/SYSRET path self-test: MSR policy/readback, direct ring-3
## syscall ABI and register/flags preservation, legacy int 0x80 coexistence,
## blocking wait retry, fork child return, exec transition, timer preemption,
## and fast-entry/sysret audit counters.

import ./memory
import ./exceptions
import ./fastsyscall
import ./tasks
import ./timer
import ./usermode
import ./serial

const
  KatanaFastSyscallTest {.intdefine.} = -1
  MaxWaitYields = 2_000_000
  PreemptQuantumNs = 1_000_000'u64
  SpinWorkNs = 20_000_000'u64

  LegacyMessage: array[16, uint8] = [
    uint8('L'), uint8('E'), uint8('G'), uint8('A'), uint8('C'), uint8('Y'),
    uint8(':'), uint8(' '), uint8('i'), uint8('n'), uint8('t'), uint8('8'),
    uint8('0'), uint8('o'), uint8('k'), uint8('\n')]
  FastSpinMessage1: array[16, uint8] = [
    uint8('F'), uint8('1'), uint8(' '), uint8('s'), uint8('t'), uint8('a'),
    uint8('r'), uint8('t'), uint8('F'), uint8('1'), uint8(' '), uint8('d'),
    uint8('o'), uint8('n'), uint8('e'), uint8('\n')]
  FastSpinMessage2: array[16, uint8] = [
    uint8('F'), uint8('2'), uint8(' '), uint8('s'), uint8('t'), uint8('a'),
    uint8('r'), uint8('t'), uint8('F'), uint8('2'), uint8(' '), uint8('d'),
    uint8('o'), uint8('n'), uint8('e'), uint8('\n')]

var
  observedPreemptSwitches: uint64 = 0'u64

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fastFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: FASTSYSCALL FAIL: ")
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

proc waitTaskDone(id: TaskId, label: string) =
  var spins = 0
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      fastFail(label)

proc reapTask(id: TaskId, label: string): uint64 =
  if not taskReap(id, result):
    fastFail(label)

proc checkNoLeaks(framesBefore: uint64, label: string) =
  if taskCount() != 1:
    fastFail(label)
  if freeFrameCount() != framesBefore:
    fastFail("fast syscall test leaked frames")

proc runPolicyChecks() =
  if not userModeInitialized():
    fastFail("user mode was not initialized")
  if not fastSyscallInitialized():
    fastFail("fast syscall path was not initialized")
  if not fastSyscallPolicyOk():
    fastFail("SYSCALL/SYSRET MSR policy check failed")
  if fastSyscallFmask() != 0x47700'u64:
    fastFail("unexpected FMASK constant")
  if idtGateDpl(int(SyscallVector)) != 3 or
      not idtGatePresent(int(SyscallVector)):
    fastFail("legacy int 0x80 gate is not present at DPL 3")
  if not taskAllStackCanariesIntact():
    fastFail("stack canary corrupt before fast syscall test")

proc runFastProbe() =
  let framesBefore = freeFrameCount()
  let userBefore = userAuditSnapshot()
  let sysretBefore = fastSysretCount()
  let id = userCreateTask(userImageFastProbe())
  if id == 0'u32:
    fastFail("could not spawn fast syscall probe")
  waitTaskDone(id, "fast syscall probe did not exit")
  if reapTask(id, "could not reap fast syscall probe") != 0'u64:
    fastFail("fast syscall probe exited nonzero")
  let userAfter = userAuditSnapshot()
  let sysretDelta = fastSysretCount() - sysretBefore
  if userAfter.syscalls != userBefore.syscalls + 4'u64:
    fastFail("fast probe syscall count mismatch")
  if userAfter.fastSyscalls != userBefore.fastSyscalls + 4'u64:
    fastFail("fast probe fast-entry count mismatch")
  if userAfter.fastSyscalls - userBefore.fastSyscalls !=
      userAfter.syscalls - userBefore.syscalls:
    fastFail("fast probe added legacy syscall entries")
  if sysretDelta != 3'u64:
    fastFail("fast probe sysret count mismatch")
  if userAfter.writes != userBefore.writes + 1'u64 or
      userAfter.yields != userBefore.yields + 1'u64 or
      userAfter.exits != userBefore.exits + 1'u64 or
      userAfter.unknownSyscalls != userBefore.unknownSyscalls + 1'u64:
    fastFail("fast probe audit counters mismatch")
  if userAfter.userFaults != userBefore.userFaults:
    fastFail("fast syscall probe faulted")
  checkNoLeaks(framesBefore, "fast syscall probe left tasks behind")
  discard serial.writeString("FASTSYSCALL: probe ok\n")

proc runLegacyProbe() =
  let framesBefore = freeFrameCount()
  let userBefore = userAuditSnapshot()
  let sysretBefore = fastSysretCount()
  var msg = LegacyMessage
  let id = userCreateTask(userImageProbe(), cast[pointer](addr msg[0]), 16'u64)
  if id == 0'u32:
    fastFail("could not spawn legacy int 0x80 probe")
  waitTaskDone(id, "legacy int 0x80 probe did not exit")
  if reapTask(id, "could not reap legacy int 0x80 probe") != 0'u64:
    fastFail("legacy int 0x80 probe exited nonzero")
  let userAfter = userAuditSnapshot()
  if userAfter.syscalls != userBefore.syscalls + 3'u64:
    fastFail("legacy probe syscall count mismatch")
  if userAfter.fastSyscalls != userBefore.fastSyscalls:
    fastFail("legacy probe incremented fast-entry count")
  if fastSysretCount() != sysretBefore:
    fastFail("legacy probe incremented sysret count")
  if userAfter.writes != userBefore.writes + 1'u64 or
      userAfter.yields != userBefore.yields + 1'u64 or
      userAfter.exits != userBefore.exits + 1'u64:
    fastFail("legacy probe audit counters mismatch")
  if userAfter.userFaults != userBefore.userFaults:
    fastFail("legacy int 0x80 probe faulted")
  checkNoLeaks(framesBefore, "legacy int 0x80 probe left tasks behind")

proc runFastForkWait() =
  let framesBefore = freeFrameCount()
  let userBefore = userAuditSnapshot()
  let sysretBefore = fastSysretCount()
  let id = userCreateTask(userImageFastFork())
  if id == 0'u32:
    fastFail("could not spawn fast fork/wait probe")
  waitTaskDone(id, "fast fork/wait probe did not exit")
  if reapTask(id, "could not reap fast fork/wait probe") != 0'u64:
    fastFail("fast fork/wait probe exited nonzero")
  let userAfter = userAuditSnapshot()
  let sysretDelta = fastSysretCount() - sysretBefore
  if userAfter.fastSyscalls != userBefore.fastSyscalls + 8'u64:
    fastFail("fast fork/wait entry count mismatch")
  if sysretDelta != 7'u64:
    fastFail("fast fork/wait sysret count mismatch")
  if userAfter.forks != userBefore.forks + 1'u64 or
      userAfter.forkFaults != userBefore.forkFaults:
    fastFail("fast fork audit counters mismatch")
  if userAfter.waitBlocks != userBefore.waitBlocks + 1'u64 or
      userAfter.waits != userBefore.waits + 1'u64:
    fastFail("fast wait blocking audit counters mismatch")
  if userAfter.yields != userBefore.yields + 2'u64 or
      userAfter.writes != userBefore.writes + 1'u64 or
      userAfter.exits != userBefore.exits + 2'u64:
    fastFail("fast fork/wait child audit counters mismatch")
  if userAfter.userFaults != userBefore.userFaults:
    fastFail("fast fork/wait probe faulted")
  checkNoLeaks(framesBefore, "fast fork/wait probe left tasks behind")
  discard serial.writeString("FASTSYSCALL: fork ok\n")

proc runFastExec() =
  let framesBefore = freeFrameCount()
  let userBefore = userAuditSnapshot()
  let sysretBefore = fastSysretCount()
  let id = userCreateTask(userImageFastExec())
  if id == 0'u32:
    fastFail("could not spawn fast exec probe")
  waitTaskDone(id, "fast exec probe did not exit")
  if reapTask(id, "could not reap fast exec probe") != 42'u64:
    fastFail("fast exec child status mismatch")
  let userAfter = userAuditSnapshot()
  if userAfter.execs != userBefore.execs + 1'u64 or
      userAfter.execFaults != userBefore.execFaults:
    fastFail("fast exec audit counters mismatch")
  if userAfter.fastSyscalls != userBefore.fastSyscalls + 1'u64:
    fastFail("fast exec entry count mismatch")
  if fastSysretCount() != sysretBefore + 1'u64:
    fastFail("fast exec sysret count mismatch")
  if userAfter.userFaults != userBefore.userFaults:
    fastFail("fast exec child faulted")
  checkNoLeaks(framesBefore, "fast exec probe left tasks behind")
  discard serial.writeString("FASTSYSCALL: exec ok\n")

proc runFastPreemption() =
  let hz = tscHz()
  if hz == 0'u64:
    fastFail("TSC rate is zero")
  let ticks = (hz * SpinWorkNs) div 1_000_000_000'u64
  var msg1 = FastSpinMessage1
  var msg2 = FastSpinMessage2
  let framesBefore = freeFrameCount()
  let taskBefore = taskAuditSnapshot()
  let userBefore = userAuditSnapshot()
  let sysretBefore = fastSysretCount()
  if not taskEnablePreemption(PreemptQuantumNs):
    fastFail("could not enable preemption for fast syscall test")
  let id1 = userCreateTask(userImageFastSpin(),
    cast[pointer](addr msg1[0]), 16'u64, ticks)
  let id2 = userCreateTask(userImageFastSpin(),
    cast[pointer](addr msg2[0]), 16'u64, ticks)
  if id1 == 0'u32 or id2 == 0'u32:
    discard taskDisablePreemption()
    fastFail("could not spawn fast syscall spinner tasks")
  var spins = 0
  while taskState(id1) != tsDone or taskState(id2) != tsDone:
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      discard taskDisablePreemption()
      fastFail("fast syscall spinner tasks did not finish")
  if not taskDisablePreemption():
    fastFail("preemption was not active before disable")
  let taskAfter = taskAuditSnapshot()
  let userAfter = userAuditSnapshot()
  let preemptDelta = taskAfter.preemptSwitches - taskBefore.preemptSwitches
  if preemptDelta == 0'u64:
    fastFail("timer did not preempt fast syscall user tasks")
  observedPreemptSwitches = preemptDelta
  if userAfter.fastSyscalls != userBefore.fastSyscalls + 6'u64:
    fastFail("fast spinner entry count mismatch")
  if fastSysretCount() != sysretBefore + 4'u64:
    fastFail("fast spinner sysret count mismatch")
  if userAfter.writes != userBefore.writes + 4'u64 or
      userAfter.exits != userBefore.exits + 2'u64:
    fastFail("fast spinner audit counters mismatch")
  if userAfter.userFaults != userBefore.userFaults:
    fastFail("fast spinner faulted")
  if reapTask(id1, "could not reap fast spinner 1") != 0'u64 or
      reapTask(id2, "could not reap fast spinner 2") != 0'u64:
    fastFail("fast spinner exit status not zero")
  checkNoLeaks(framesBefore, "fast syscall spinner left tasks behind")
  discard serial.writeString("FASTSYSCALL: preempt ok\n")

proc runPositive() =
  runPolicyChecks()
  runFastProbe()
  runLegacyProbe()
  runFastForkWait()
  runFastExec()
  runFastPreemption()
  if not fastSyscallPolicyOk():
    fastFail("SYSCALL/SYSRET MSR policy drifted after tests")
  if not taskAllStackCanariesIntact():
    fastFail("stack canary corrupt after fast syscall test")
  if tssRsp0() != 0'u64:
    fastFail("TSS rsp0 not cleared after fast syscall test")
  let user = userAuditSnapshot()
  discard serial.writeString("FASTSYSCALL: summary fastEntries=")
  writeU64(user.fastSyscalls)
  discard serial.writeString(" sysret=")
  writeU64(fastSysretCount())
  discard serial.writeString(" preemptSwitches=")
  writeU64(observedPreemptSwitches)
  discard serial.writeString("\n")
  discard serial.writeString("KATANA: FASTSYSCALL OK\n")
  katanaHalt()

proc fastSyscallTestVariant*(): int =
  when KatanaFastSyscallTest >= 0:
    KatanaFastSyscallTest
  else:
    -1

proc runFastSyscallTest*(which: int) =
  if which != 1:
    fastFail("bad fast syscall test variant")
  runPositive()
