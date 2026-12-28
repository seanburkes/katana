## Sessions and job-control self-test: ring-3 /bin/jobprobe model checks plus
## audit/cleanup accounting.

import ./memory
import ./exceptions
import ./fs
import ./elf
import ./usermode
import ./tasks
import ./tty
import ./serial

const
  KatanaJobTest {.intdefine.} = -1
  MaxWaitYields = 2_000_000

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: JOB FAIL: ")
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

proc require(cond: bool, reason: string) =
  if not cond:
    fail(reason)

proc waitAndReap(id: TaskId): uint64 =
  var spins = 0
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      fail("jobprobe did not finish")
  if not taskReap(id, result):
    fail("could not reap jobprobe")

proc spawnProbe(mode: static string): TaskId =
  var err = 0'u64
  var args: array[1, ElfArg]
  for i in 0 ..< mode.len:
    args[0].bytes[i] = uint8(ord(mode[i]))
  args[0].length = uint64(mode.len)
  var path: array[14, uint8]
  const pathText = "/bin/jobprobe"
  for i in 0 ..< pathText.len:
    path[i] = uint8(ord(pathText[i]))
  var res = loadElfPathForTask(0'u32, addr path[0], uint64(pathText.len),
    cast[ptr UncheckedArray[ElfArg]](addr args[0]), 1, err)
  require(err == 0'u64 and res.error == elfOk,
    "could not load /bin/jobprobe")
  let id = spawnLoadedElf(res, 0'u32)
  require(id != 0'u32, "could not spawn /bin/jobprobe")
  id

proc runPositive() =
  let framesBefore = freeFrameCount()
  ttyInit()
  ttyResetSessionForTest()
  let before = userAuditSnapshot()
  let id = spawnProbe("model")
  let status = waitAndReap(id)
  if status != 0'u64:
    discard serial.writeString("JOB: probe status=")
    writeU64(status)
    discard serial.writeString("\n")
    fail("jobprobe model exited nonzero")
  let after = userAuditSnapshot()
  require(after.getpidCalls > before.getpidCalls,
    "getpid audit did not advance")
  require(after.setpgidCalls > before.setpgidCalls,
    "setpgid audit did not advance")
  require(after.setpgidFaults > before.setpgidFaults,
    "setpgid fault audit did not advance")
  require(after.getpgidCalls > before.getpgidCalls,
    "getpgid audit did not advance")
  require(after.setsidCalls > before.setsidCalls,
    "setsid audit did not advance")
  require(after.getsidCalls > before.getsidCalls,
    "getsid audit did not advance")
  require(after.tcgetpgrpCalls > before.tcgetpgrpCalls,
    "tcgetpgrp audit did not advance")
  require(after.tcsetpgrpCalls > before.tcsetpgrpCalls,
    "tcsetpgrp audit did not advance")
  require(after.tcsetpgrpFaults > before.tcsetpgrpFaults,
    "tcsetpgrp fault audit did not advance")
  require(after.groupKills > before.groupKills,
    "group kill audit did not advance")
  require(after.signalsStopped > before.signalsStopped,
    "stop audit did not advance")
  require(after.signalsContinued > before.signalsContinued,
    "continue audit did not advance")
  require(taskCount() == 1, "job test left tasks behind")
  require(fsOpenHandleCount() == 0 and fsOpenDescriptionCount() == 0,
    "job test leaked descriptors")
  require(freeFrameCount() == framesBefore, "job test leaked frames")
  require(taskAllStackCanariesIntact(), "stack canary corrupt after job test")
  require(tssRsp0() == 0'u64, "TSS rsp0 not cleared after job test")
  ttyResetSessionForTest()
  discard serial.writeString("JOB: summary getpid=")
  writeU64(after.getpidCalls - before.getpidCalls)
  discard serial.writeString(" setpgid=")
  writeU64(after.setpgidCalls - before.setpgidCalls)
  discard serial.writeString(" setsid=")
  writeU64(after.setsidCalls - before.setsidCalls)
  discard serial.writeString(" tcsetpgrp=")
  writeU64(after.tcsetpgrpCalls - before.tcsetpgrpCalls)
  discard serial.writeString(" groupkills=")
  writeU64(after.groupKills - before.groupKills)
  discard serial.writeString(" stops=")
  writeU64(after.signalsStopped - before.signalsStopped)
  discard serial.writeString(" conts=")
  writeU64(after.signalsContinued - before.signalsContinued)
  discard serial.writeString("\n")
  discard serial.writeString("KATANA: JOB OK\n")
  katanaHalt()

proc jobTestVariant*(): int =
  when KatanaJobTest >= 0:
    KatanaJobTest
  else:
    -1

proc runJobTest*(which: int) =
  if which != 1:
    fail("bad JOB test variant")
  runPositive()
