## XSAVE/AVX per-task state self-test: CPUID/CR/XCR0 policy, XSAVE state size,
## ring-3 AVX (YMM) isolation across yields and timer preemption, fork
## inheritance/isolation, and exec default reset via /bin/child.

import ./memory
import ./paging
import ./exceptions
import ./fpu
import ./tasks
import ./timer
import ./usermode
import ./serial

const
  KatanaXsaveTest {.intdefine.} = -1
  MaxWaitYields = 2_000_000
  PreemptQuantumNs = 1_000_000'u64
  SpinWorkNs = 20_000_000'u64
  MinXsaveAvxBytes = 832'u64

var
  observedPreemptSwitches: uint64 = 0'u64

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc xsaveFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: XSAVE FAIL: ")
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

proc putU32(buf: var array[128, uint8], off: int, value: uint32) =
  for i in 0 ..< 4:
    buf[off + i] = uint8((value shr (i * 8)) and 0xFF'u32)

proc putU64(buf: var array[128, uint8], off: int, value: uint64) =
  for i in 0 ..< 8:
    buf[off + i] = uint8((value shr (i * 8)) and 0xFF'u64)

proc reapTask(id: TaskId, label: string): uint64 =
  if not taskReap(id, result):
    xsaveFail(label)

proc waitTaskDone(id: TaskId, label: string) =
  var spins = 0
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      xsaveFail(label)

proc runStateIsolation() =
  let hz = tscHz()
  if hz == 0'u64:
    xsaveFail("TSC rate is zero")
  let ticks = (hz * SpinWorkNs) div 1_000_000_000'u64
  var dataA, dataB: array[128, uint8]
  for i in 0 ..< 128:
    dataA[i] = 0'u8
    dataB[i] = 0'u8
  # Task A: distinct YMM0/YMM1 256-bit patterns, default MXCSR.
  putU64(dataA, 0, 0x1122334455667788'u64)
  putU64(dataA, 8, 0x0102030405060708'u64)
  putU64(dataA, 16, 0xA1A2A3A4A5A6A7A8'u64)
  putU64(dataA, 24, 0xB1B2B3B4B5B6B7B8'u64)
  putU64(dataA, 32, 0x123456789ABCDEF0'u64)
  putU64(dataA, 40, 0x0F0E0D0C0B0A0908'u64)
  putU64(dataA, 48, 0xC1C2C3C4C5C6C7C8'u64)
  putU64(dataA, 56, 0xD1D2D3D4D5D6D7D8'u64)
  putU64(dataA, 64, ticks)
  putU32(dataA, 72, 0x1F80'u32)
  # Task B: distinct patterns and round-down MXCSR.
  putU64(dataB, 0, 0x8877665544332211'u64)
  putU64(dataB, 8, 0x0807060504030201'u64)
  putU64(dataB, 16, 0x1817161514131211'u64)
  putU64(dataB, 24, 0x2827262524232221'u64)
  putU64(dataB, 32, 0xFEDCBA9876543210'u64)
  putU64(dataB, 40, 0x08090A0B0C0D0E0F'u64)
  putU64(dataB, 48, 0x3837363534333231'u64)
  putU64(dataB, 56, 0x4847464544434241'u64)
  putU64(dataB, 64, ticks)
  putU32(dataB, 72, 0x3F80'u32)

  let framesBefore = freeFrameCount()
  let auditBefore = taskAuditSnapshot()
  let userBefore = userAuditSnapshot()
  if not taskEnablePreemption(PreemptQuantumNs):
    xsaveFail("could not enable preemption for XSAVE state test")
  let idA = userCreateTask(userImageAvxState(),
    cast[pointer](addr dataA[0]), 128'u64)
  let idB = userCreateTask(userImageAvxState(),
    cast[pointer](addr dataB[0]), 128'u64)
  if idA == 0'u32 or idB == 0'u32:
    discard taskDisablePreemption()
    xsaveFail("could not spawn XSAVE state tasks")
  var spins = 0
  while taskState(idA) != tsDone or taskState(idB) != tsDone:
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      discard taskDisablePreemption()
      xsaveFail("XSAVE state tasks did not finish")
  if not taskDisablePreemption():
    xsaveFail("preemption was not active before disable")

  let auditAfter = taskAuditSnapshot()
  let userAfter = userAuditSnapshot()
  if auditAfter.preemptSwitches <= auditBefore.preemptSwitches:
    xsaveFail("timer did not preempt XSAVE state tasks")
  if userAfter.exits < userBefore.exits + 2'u64:
    xsaveFail("XSAVE state tasks did not exit through syscall")
  if userAfter.userFaults != userBefore.userFaults:
    xsaveFail("XSAVE state task faulted")
  observedPreemptSwitches =
    auditAfter.preemptSwitches - auditBefore.preemptSwitches
  if reapTask(idA, "could not reap XSAVE task A") != 0'u64 or
      reapTask(idB, "could not reap XSAVE task B") != 0'u64:
    xsaveFail("XSAVE state task exit status not zero")
  if taskCount() != 1:
    xsaveFail("XSAVE state test left tasks behind")
  if freeFrameCount() != framesBefore:
    xsaveFail("XSAVE state test leaked frames")

proc runForkIsolation() =
  var data: array[128, uint8]
  for i in 0 ..< 128:
    data[i] = 0'u8
  putU64(data, 0, 0x123456789ABCDEF0'u64)
  putU64(data, 8, 0x0102030405060708'u64)
  putU64(data, 16, 0x1112131415161718'u64)
  putU64(data, 24, 0x2122232425262728'u64)
  putU64(data, 32, 0x0FEDCBA987654321'u64)
  putU64(data, 40, 0x0807060504030201'u64)
  putU64(data, 48, 0x8182838485868788'u64)
  putU64(data, 56, 0x9192939495969798'u64)
  putU64(data, 64, 0xA1A2A3A4A5A6A7A8'u64)
  putU64(data, 72, 0xB1B2B3B4B5B6B7B8'u64)
  putU64(data, 80, 0xC1C2C3C4C5C6C7C8'u64)
  putU64(data, 88, 0xD1D2D3D4D5D6D7D8'u64)
  putU64(data, 96, 0x3132333435363738'u64)
  putU64(data, 104, 0x4142434445464748'u64)
  putU64(data, 112, 0x5152535455565758'u64)
  putU64(data, 120, 0x6162636465666768'u64)
  let framesBefore = freeFrameCount()
  let userBefore = userAuditSnapshot()
  let id = userCreateTask(userImageAvxFork(),
    cast[pointer](addr data[0]), 128'u64)
  if id == 0'u32:
    xsaveFail("could not spawn XSAVE fork task")
  waitTaskDone(id, "XSAVE fork task did not finish")
  if reapTask(id, "could not reap XSAVE fork task") != 0'u64:
    xsaveFail("XSAVE fork task exited nonzero")
  let userAfter = userAuditSnapshot()
  if userAfter.forks != userBefore.forks + 1'u64:
    xsaveFail("XSAVE fork audit mismatch")
  if userAfter.forkFaults != userBefore.forkFaults:
    xsaveFail("XSAVE fork failed unexpectedly")
  if userAfter.userFaults != userBefore.userFaults:
    xsaveFail("XSAVE fork task faulted")
  if taskCount() != 1:
    xsaveFail("XSAVE fork test left tasks behind")
  if freeFrameCount() != framesBefore:
    xsaveFail("XSAVE fork test leaked frames")

proc runExecReset() =
  let framesBefore = freeFrameCount()
  let userBefore = userAuditSnapshot()
  let id = userCreateTask(userImageAvxExec())
  if id == 0'u32:
    xsaveFail("could not spawn XSAVE exec task")
  waitTaskDone(id, "XSAVE exec task did not finish")
  let status = reapTask(id, "could not reap XSAVE exec task")
  if status != 42'u64:
    xsaveFail("XSAVE exec child status mismatch")
  let userAfter = userAuditSnapshot()
  if userAfter.execs != userBefore.execs + 1'u64:
    xsaveFail("XSAVE exec audit mismatch")
  if userAfter.execFaults != userBefore.execFaults:
    xsaveFail("XSAVE exec failed unexpectedly")
  if userAfter.userFaults != userBefore.userFaults:
    xsaveFail("XSAVE exec child faulted")
  if taskCount() != 1:
    xsaveFail("XSAVE exec test left tasks behind")
  if freeFrameCount() != framesBefore:
    xsaveFail("XSAVE exec test leaked frames")

proc runPositive() =
  if not userModeInitialized():
    xsaveFail("user mode was not initialized")
  if not fpuInitialized():
    xsaveFail("FPU state support was not initialized")
  if fpuMode() != fmXsave:
    xsaveFail("XSAVE mode was not selected")
  if fpuStateBytes() < MinXsaveAvxBytes or
      fpuStateBytes() > uint64(FpuStateSize):
    xsaveFail("XSAVE state size out of range")
  if not fpuPolicyOk():
    xsaveFail("XSAVE/AVX policy is not enabled")
  if not taskAllStackCanariesIntact():
    xsaveFail("stack canary corrupt before XSAVE test")
  if currentAddressSpaceRoot() != pagingRootPhys():
    xsaveFail("boot task is not on the kernel root")

  runStateIsolation()
  discard serial.writeString("XSAVE: state ok\n")
  runForkIsolation()
  discard serial.writeString("XSAVE: fork ok\n")
  runExecReset()
  discard serial.writeString("XSAVE: exec ok\n")

  if not taskAllStackCanariesIntact():
    xsaveFail("stack canary corrupt after XSAVE test")
  if tssRsp0() != 0'u64:
    xsaveFail("TSS rsp0 not cleared after XSAVE test")
  discard serial.writeString("XSAVE: summary mode=xsave stateBytes=")
  writeU64(fpuStateBytes())
  discard serial.writeString(" preemptSwitches=")
  writeU64(observedPreemptSwitches)
  discard serial.writeString("\n")
  discard serial.writeString("KATANA: XSAVE OK\n")
  katanaHalt()

proc xsaveTestVariant*(): int =
  when KatanaXsaveTest >= 0:
    KatanaXsaveTest
  else:
    -1

proc runXsaveTest*() =
  runPositive()
