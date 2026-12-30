## Per-task FPU/SIMD state self-test: FXSAVE/FXRSTOR policy, ring-3 x87/SSE
## execution, state isolation across yields and timer preemption, fork
## inheritance/isolation, and exec reset to the default state image.

import ./memory
import ./paging
import ./exceptions
import ./fpu
import ./tasks
import ./timer
import ./usermode
import ./serial

const
  KatanaFpuTest {.intdefine.} = -1
  MaxWaitYields = 2_000_000

  PreemptQuantumNs = 1_000_000'u64
  SpinWorkNs = 20_000_000'u64

var
  observedPreemptSwitches: uint64 = 0'u64

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fpuFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: FPU FAIL: ")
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

proc putU32(buf: var array[32, uint8], off: int, value: uint32) =
  for i in 0 ..< 4:
    buf[off + i] = uint8((value shr (i * 8)) and 0xFF'u32)

proc putU64(buf: var array[32, uint8], off: int, value: uint64) =
  for i in 0 ..< 8:
    buf[off + i] = uint8((value shr (i * 8)) and 0xFF'u64)

proc reapTask(id: TaskId, label: string): uint64 =
  if not taskReap(id, result):
    fpuFail(label)

proc waitTaskDone(id: TaskId, label: string) =
  var spins = 0
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      fpuFail(label)

proc runStateIsolation() =
  let hz = tscHz()
  if hz == 0'u64:
    fpuFail("TSC rate is zero")
  let ticks = (hz * SpinWorkNs) div 1_000_000_000'u64
  var dataA, dataB: array[32, uint8]
  for i in 0 ..< 32:
    dataA[i] = 0'u8
    dataB[i] = 0'u8
  # Task A: xmm0 pattern, 2.0 double bits, ticks, default MXCSR.
  putU64(dataA, 0, 0x1122334455667788'u64)
  putU64(dataA, 8, 0x4000000000000000'u64)
  putU64(dataA, 16, ticks)
  putU32(dataA, 24, 0x1F80'u32)
  # Task B: distinct pattern, 0.5 double bits, ticks, round-down MXCSR.
  putU64(dataB, 0, 0x8877665544332211'u64)
  putU64(dataB, 8, 0x3FE0000000000000'u64)
  putU64(dataB, 16, ticks)
  putU32(dataB, 24, 0x3F80'u32)

  let framesBefore = freeFrameCount()
  let auditBefore = taskAuditSnapshot()
  let userBefore = userAuditSnapshot()
  if not taskEnablePreemption(PreemptQuantumNs):
    fpuFail("could not enable preemption for FPU state test")
  let idA = userCreateTask(userImageFpState(),
    cast[pointer](addr dataA[0]), 32'u64)
  let idB = userCreateTask(userImageFpState(),
    cast[pointer](addr dataB[0]), 32'u64)
  if idA == 0'u32 or idB == 0'u32:
    discard taskDisablePreemption()
    fpuFail("could not spawn FPU state tasks")
  var spins = 0
  while taskState(idA) != tsDone or taskState(idB) != tsDone:
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      discard taskDisablePreemption()
      fpuFail("FPU state tasks did not finish")
  if not taskDisablePreemption():
    fpuFail("preemption was not active before disable")

  let auditAfter = taskAuditSnapshot()
  let userAfter = userAuditSnapshot()
  if auditAfter.preemptSwitches <= auditBefore.preemptSwitches:
    fpuFail("timer did not preempt FPU state tasks")
  if userAfter.exits < userBefore.exits + 2'u64:
    fpuFail("FPU state tasks did not exit through syscall")
  if userAfter.userFaults != userBefore.userFaults:
    fpuFail("FPU state task faulted")
  observedPreemptSwitches =
    auditAfter.preemptSwitches - auditBefore.preemptSwitches
  if reapTask(idA, "could not reap FPU task A") != 0'u64 or
      reapTask(idB, "could not reap FPU task B") != 0'u64:
    fpuFail("FPU state task exit status not zero")
  if taskCount() != 1:
    fpuFail("FPU state test left tasks behind")
  if freeFrameCount() != framesBefore:
    fpuFail("FPU state test leaked frames")

proc runForkIsolation() =
  var data: array[32, uint8]
  for i in 0 ..< 32:
    data[i] = 0'u8
  putU64(data, 0, 0x123456789ABCDEF0'u64)
  putU64(data, 8, 0x0FEDCBA987654321'u64)
  putU64(data, 16, 0x4000000000000000'u64)
  let framesBefore = freeFrameCount()
  let userBefore = userAuditSnapshot()
  let id = userCreateTask(userImageFpFork(),
    cast[pointer](addr data[0]), 24'u64)
  if id == 0'u32:
    fpuFail("could not spawn FPU fork task")
  waitTaskDone(id, "FPU fork task did not finish")
  if reapTask(id, "could not reap FPU fork task") != 0'u64:
    fpuFail("FPU fork task exited nonzero")
  let userAfter = userAuditSnapshot()
  if userAfter.forks != userBefore.forks + 1'u64:
    fpuFail("FPU fork audit mismatch")
  if userAfter.forkFaults != userBefore.forkFaults:
    fpuFail("FPU fork failed unexpectedly")
  if userAfter.userFaults != userBefore.userFaults:
    fpuFail("FPU fork task faulted")
  if taskCount() != 1:
    fpuFail("FPU fork test left tasks behind")
  if freeFrameCount() != framesBefore:
    fpuFail("FPU fork test leaked frames")

proc runExecReset() =
  let framesBefore = freeFrameCount()
  let userBefore = userAuditSnapshot()
  let id = userCreateTask(userImageFpExec())
  if id == 0'u32:
    fpuFail("could not spawn FPU exec task")
  waitTaskDone(id, "FPU exec task did not finish")
  let status = reapTask(id, "could not reap FPU exec task")
  if status != 42'u64:
    fpuFail("FPU exec child status mismatch")
  let userAfter = userAuditSnapshot()
  if userAfter.execs != userBefore.execs + 1'u64:
    fpuFail("FPU exec audit mismatch")
  if userAfter.execFaults != userBefore.execFaults:
    fpuFail("FPU exec failed unexpectedly")
  if userAfter.userFaults != userBefore.userFaults:
    fpuFail("FPU exec child faulted")
  if taskCount() != 1:
    fpuFail("FPU exec test left tasks behind")
  if freeFrameCount() != framesBefore:
    fpuFail("FPU exec test leaked frames")

proc runPositive() =
  if not userModeInitialized():
    fpuFail("user mode was not initialized")
  if not fpuInitialized():
    fpuFail("FPU state support was not initialized")
  if not fpuPolicyOk():
    fpuFail("FPU state policy is not enabled")
  if not taskAllStackCanariesIntact():
    fpuFail("stack canary corrupt before FPU test")
  if currentAddressSpaceRoot() != pagingRootPhys():
    fpuFail("boot task is not on the kernel root")

  runStateIsolation()
  discard serial.writeString("FPU: state ok\n")
  runForkIsolation()
  discard serial.writeString("FPU: fork ok\n")
  runExecReset()
  discard serial.writeString("FPU: exec ok\n")

  if not taskAllStackCanariesIntact():
    fpuFail("stack canary corrupt after FPU test")
  if tssRsp0() != 0'u64:
    fpuFail("TSS rsp0 not cleared after FPU test")
  discard serial.writeString("FPU: summary mode=")
  if fpuMode() == fmXsave:
    discard serial.writeString("xsave")
  else:
    discard serial.writeString("fxsave")
  discard serial.writeString(" preemptSwitches=")
  writeU64(observedPreemptSwitches)
  discard serial.writeString("\n")
  discard serial.writeString("KATANA: FPU OK\n")
  katanaHalt()

proc fpuTestVariant*(): int =
  when KatanaFpuTest >= 0:
    KatanaFpuTest
  else:
    -1

proc runFpuTest*(which: int) =
  if which != 1:
    fpuFail("bad FPU test variant")
  runPositive()
