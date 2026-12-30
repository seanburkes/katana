## Environment strings and argv[0] synthesis self-test. Exercises the bounded
## per-task environment model, loader stack/env inheritance, synth argv[0],
## ring-3 syscalls through /bin/envprobe, fork/spawn/exec behavior, audit
## deltas, and resource cleanup.

import ./memory
import ./exceptions
import ./fs
import ./usermode
import ./tasks
import ./serial

const
  KatanaEnvTest {.intdefine.} = -1

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: ENV FAIL: ")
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

proc bytesEqual(buf: ptr uint8, expected: static string): bool =
  let p = cast[ptr UncheckedArray[uint8]](buf)
  for i in 0 ..< expected.len:
    if p[i] != uint8(ord(expected[i])):
      return false
  true

proc setEnvLit(id: TaskId, name, value: static string, overwrite: bool): TaskEnvError =
  var nb: array[TaskEnvNameMax, uint8]
  var vb: array[TaskEnvValueMax, uint8]
  for i in 0 ..< name.len:
    nb[i] = uint8(ord(name[i]))
  for i in 0 ..< value.len:
    vb[i] = uint8(ord(value[i]))
  taskEnvSet(id, addr nb[0], name.len, addr vb[0], value.len, overwrite)

proc expectGet(id: TaskId, name, expected: static string, label: string) =
  var nb: array[TaskEnvNameMax, uint8]
  for i in 0 ..< name.len:
    nb[i] = uint8(ord(name[i]))
  var outBuf: array[TaskEnvValueMax + 1, uint8]
  var outLen = 0'u64
  let err = taskEnvGet(id, addr nb[0], name.len, addr outBuf[0],
    uint64(sizeof(outBuf)), outLen)
  if err != teOk or outLen != uint64(expected.len) or
      not bytesEqual(addr outBuf[0], expected) or
      outBuf[expected.len] != 0'u8:
    discard serial.writeString("ENV: get mismatch: ")
    discard serial.writeString(label)
    discard serial.writeString("\n")
    fail("environment get mismatch")

proc expectEntry(id: TaskId, index: int, expected: static string,
    label: string) =
  var outBuf: array[TaskEnvEntryMax, uint8]
  var outLen = 0'u64
  let err = taskEnvEntry(id, index, addr outBuf[0], uint64(sizeof(outBuf)),
    outLen)
  if err != teOk or outLen != uint64(expected.len) or
      not bytesEqual(addr outBuf[0], expected):
    discard serial.writeString("ENV: entry mismatch: ")
    discard serial.writeString(label)
    discard serial.writeString("\n")
    fail("environment entry mismatch")

proc testEnvModel() =
  let id = TaskId(MaxTasks - 1)
  var nameBuf: array[TaskEnvNameMax, uint8]
  var valueBuf: array[TaskEnvValueMax, uint8]
  var outBuf: array[TaskEnvValueMax + 1, uint8]
  var outLen = 0'u64

  if taskEnvCount(id) != 0:
    fail("synthetic task environment not empty")
  if setEnvLit(id, "A", "1", true) != teOk or taskEnvCount(id) != 1:
    fail("set first environment entry failed")
  expectGet(id, "A", "1", "first")
  if setEnvLit(id, "A", "2", false) != teOk:
    fail("setenv without overwrite failed")
  expectGet(id, "A", "1", "preserve-existing")
  if setEnvLit(id, "A", "2", true) != teOk:
    fail("setenv overwrite failed")
  expectGet(id, "A", "2", "overwrite")
  if setEnvLit(id, "B", "two", true) != teOk or taskEnvCount(id) != 2:
    fail("set second environment entry failed")
  expectEntry(id, 0, "A=2", "order-0")
  expectEntry(id, 1, "B=two", "order-1")

  # Invalid names and values are rejected.
  if taskEnvSet(id, addr nameBuf[0], 0, addr valueBuf[0], 0, true) !=
      teInvalidName:
    fail("empty environment name accepted")
  nameBuf[0] = uint8(ord('1'))
  if taskEnvSet(id, addr nameBuf[0], 1, addr valueBuf[0], 0, true) !=
      teInvalidName:
    fail("digit-leading environment name accepted")
  nameBuf[0] = uint8(ord('A'))
  nameBuf[1] = uint8(ord('='))
  if taskEnvSet(id, addr nameBuf[0], 2, addr valueBuf[0], 0, true) !=
      teInvalidName:
    fail("environment name containing '=' accepted")
  for i in 0 ..< TaskEnvNameMax + 1:
    nameBuf[i mod TaskEnvNameMax] = uint8(ord('A'))
  if taskEnvSet(id, addr nameBuf[0], TaskEnvNameMax + 1, addr valueBuf[0],
      0, true) != teInvalidName:
    fail("overlong environment name accepted")
  for i in 0 ..< TaskEnvValueMax + 1:
    valueBuf[i mod TaskEnvValueMax] = uint8(ord('x'))
  if taskEnvSet(id, addr nameBuf[0], 1, addr valueBuf[0],
      TaskEnvValueMax + 1, true) == teOk:
    fail("overlong environment value accepted")

  # Fill all eight slots and reject the ninth.
  if setEnvLit(id, "C", "3", true) != teOk or
      setEnvLit(id, "D", "4", true) != teOk or
      setEnvLit(id, "E", "5", true) != teOk or
      setEnvLit(id, "F", "6", true) != teOk or
      setEnvLit(id, "G", "7", true) != teOk or
      setEnvLit(id, "H", "8", true) != teOk or taskEnvCount(id) != 8:
    fail("environment table fill failed")
  if setEnvLit(id, "I", "9", true) != teNoSpace:
    fail("environment table accepted ninth entry")

  # Unset removes the entry and preserves the order of survivors.
  var bName: array[4, uint8]
  bName[0] = uint8(ord('B'))
  if taskEnvUnset(id, addr bName[0], 1) != teOk or taskEnvCount(id) != 7:
    fail("environment unset failed")
  if taskEnvUnset(id, addr bName[0], 1) != teNoEnt:
    fail("environment unset missing did not report teNoEnt")
  expectEntry(id, 0, "A=2", "shift-0")
  expectEntry(id, 1, "C=3", "shift-1")

  # Short buffers and missing entries report bounded errors.
  var aName: array[2, uint8]
  aName[0] = uint8(ord('A'))
  if taskEnvGet(id, addr aName[0], 1, addr outBuf[0], 1'u64, outLen) !=
      teTooBig:
    fail("short getenv buffer accepted")
  aName[0] = uint8(ord('Z'))
  if taskEnvGet(id, addr aName[0], 1, addr outBuf[0], uint64(sizeof(outBuf)),
      outLen) != teNoEnt:
    fail("missing getenv did not report teNoEnt")
  if taskEnvEntry(id, 7, addr outBuf[0], uint64(sizeof(outBuf)), outLen) !=
      teNoEnt:
    fail("past-end env entry did not report teNoEnt")
  if taskEnvEntry(id, 0, addr outBuf[0], 1'u64, outLen) != teTooBig:
    fail("short env entry buffer accepted")

proc spawnEnvProbe() =
  let framesBefore = freeFrameCount()
  let userBefore = userAuditSnapshot()
  if setEnvLit(TaskId(0), "KATANA", "enved", true) != teOk or
      setEnvLit(TaskId(0), "MODE", "alpha", true) != teOk or
      taskEnvCount(TaskId(0)) != 2:
    fail("task0 environment seeding failed")
  var spawnErr = 0'u64
  let id = spawnInitProcess("/bin/envprobe", spawnErr)
  if id == 0'u32:
    fail("could not spawn /bin/envprobe")
  var spins = 0
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > 4_000_000:
      fail("envprobe did not finish")
  var status = 0'u64
  if not taskReap(id, status):
    fail("could not reap envprobe")
  if status != 0'u64:
    discard serial.writeString("ENV: probe status=")
    writeU64(status)
    discard serial.writeString("\n")
    fail("envprobe exit status mismatch")
  let userAfter = userAuditSnapshot()
  if userAfter.getenvs <= userBefore.getenvs or
      userAfter.setenvs <= userBefore.setenvs or
      userAfter.unsetenvs <= userBefore.unsetenvs or
      userAfter.envEntries <= userBefore.envEntries:
    fail("envprobe environment audit did not advance")
  if userAfter.envErrors <= userBefore.envErrors or
      userAfter.envFaults <= userBefore.envFaults or
      userAfter.badUserCopies <= userBefore.badUserCopies:
    fail("envprobe environment error/fault audit did not advance")
  if userAfter.forks <= userBefore.forks or
      userAfter.spawns <= userBefore.spawns or
      userAfter.execs <= userBefore.execs or
      userAfter.waits <= userBefore.waits:
    fail("envprobe process audit did not advance")
  if userAfter.userFaults != userBefore.userFaults:
    fail("envprobe faulted")
  if taskCount() != 1:
    fail("task table not clean after envprobe")
  if freeFrameCount() != framesBefore:
    fail("envprobe leaked frames")
  if fsOpenHandleCount() != 0:
    fail("envprobe leaked descriptors")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after envprobe")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared after envprobe")
  if taskEnvCount(TaskId(0)) != 2:
    fail("parent environment changed by child")
  expectGet(TaskId(0), "KATANA", "enved", "parent-katana")
  expectGet(TaskId(0), "MODE", "alpha", "parent-mode")
  discard serial.writeString("ENV: summary getenvs=")
  writeU64(userAfter.getenvs - userBefore.getenvs)
  discard serial.writeString(" setenvs=")
  writeU64(userAfter.setenvs - userBefore.setenvs)
  discard serial.writeString(" unsets=")
  writeU64(userAfter.unsetenvs - userBefore.unsetenvs)
  discard serial.writeString(" entries=")
  writeU64(userAfter.envEntries - userBefore.envEntries)
  discard serial.writeString(" errors=")
  writeU64(userAfter.envErrors - userBefore.envErrors)
  discard serial.writeString(" faults=")
  writeU64(userAfter.envFaults - userBefore.envFaults)
  discard serial.writeString(" forks=")
  writeU64(userAfter.forks - userBefore.forks)
  discard serial.writeString(" spawns=")
  writeU64(userAfter.spawns - userBefore.spawns)
  discard serial.writeString(" execs=")
  writeU64(userAfter.execs - userBefore.execs)
  discard serial.writeString("\n")

proc runEnvTest*() =
  if not userModeInitialized():
    fail("user mode not initialized")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt before environment test")
  testEnvModel()
  discard serial.writeString("ENV: model ok\n")
  spawnEnvProbe()
  discard serial.writeString("KATANA: ENV OK\n")
  katanaHalt()

proc envTestVariant*(): int =
  when KatanaEnvTest >= 0:
    KatanaEnvTest
  else:
    -1
